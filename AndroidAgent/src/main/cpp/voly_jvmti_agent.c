// The library Voly attaches to a debuggable Android app:
//
//   adb shell cmd activity attach-agent <process> <this.so>=dex=<path>,socket=…,token=…
//
// ART loads it into the running app and calls Agent_OnAttach on the main
// thread. It loads the agent's dex file from memory and calls
// dev.voly.agent.Bootstrap.start(options). When requested for an emulator,
// it also registers a debugger callback for OkHttp.
//
// Attaching again (a restarted Voly) reuses the classes loaded the first
// time and only hands the new options over.

#include <jni.h>
#include <jvmti.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <android/log.h>

#define TAG "VolyAgent"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, TAG, __VA_ARGS__)

static jclass g_bootstrap = NULL;
static jmethodID g_observe_call;
static jvmtiEnv *g_network_jvmti;
static int g_peer_observer = 0;

static int clear_exception(JNIEnv *env, const char *what) {
    if (!(*env)->ExceptionCheck(env)) return 0;
    LOGE("%s failed", what);
    (*env)->ExceptionDescribe(env);
    (*env)->ExceptionClear(env);
    return 1;
}

// The agent reads a few platform internals (the list of windows and
// activities, a drawable's stroke). This library is called from platform
// code, which may lift the hidden-API filter for the process; a debuggable
// app is the only kind it can be attached to.
static void allow_hidden_apis(JNIEnv *env) {
    jclass runtime_class = (*env)->FindClass(env, "dalvik/system/VMRuntime");
    if (clear_exception(env, "finding VMRuntime") || runtime_class == NULL) return;
    jmethodID get_runtime = (*env)->GetStaticMethodID(env, runtime_class, "getRuntime", "()Ldalvik/system/VMRuntime;");
    jmethodID set_exemptions =
        (*env)->GetMethodID(env, runtime_class, "setHiddenApiExemptions", "([Ljava/lang/String;)V");
    if (clear_exception(env, "resolving setHiddenApiExemptions") || get_runtime == NULL || set_exemptions == NULL) {
        return;
    }
    jobject runtime = (*env)->CallStaticObjectMethod(env, runtime_class, get_runtime);
    if (clear_exception(env, "VMRuntime.getRuntime") || runtime == NULL) return;
    jclass string_class = (*env)->FindClass(env, "java/lang/String");
    jobjectArray prefixes = (*env)->NewObjectArray(env, 1, string_class, (*env)->NewStringUTF(env, "L"));
    if (clear_exception(env, "building the exemption list") || prefixes == NULL) return;
    (*env)->CallVoidMethod(env, runtime, set_exemptions, prefixes);
    clear_exception(env, "setHiddenApiExemptions");
}

// "dex=/data/…/voly-agent.dex,socket=…" -> "/data/…/voly-agent.dex" (malloc'd)
static char *option_value(const char *options, const char *key) {
    size_t key_length = strlen(key);
    const char *cursor = options;
    while (cursor != NULL && *cursor != '\0') {
        const char *end = strchr(cursor, ',');
        size_t length = end != NULL ? (size_t)(end - cursor) : strlen(cursor);
        if (length > key_length && strncmp(cursor, key, key_length) == 0 && cursor[key_length] == '=') {
            size_t value_length = length - key_length - 1;
            char *value = malloc(value_length + 1);
            if (value == NULL) return NULL;
            memcpy(value, cursor + key_length + 1, value_length);
            value[value_length] = '\0';
            return value;
        }
        cursor = end != NULL ? end + 1 : NULL;
    }
    return NULL;
}

static jclass load_bootstrap(JNIEnv *env, const char *dex_path) {
    FILE *file = fopen(dex_path, "rb");
    if (file == NULL) {
        LOGE("cannot open %s", dex_path);
        return NULL;
    }
    fseek(file, 0, SEEK_END);
    long size = ftell(file);
    fseek(file, 0, SEEK_SET);
    // Deliberately never freed: the runtime may keep reading the dex from it.
    void *bytes = size > 0 ? malloc((size_t)size) : NULL;
    if (bytes == NULL || fread(bytes, 1, (size_t)size, file) != (size_t)size) {
        LOGE("cannot read %s", dex_path);
        fclose(file);
        return NULL;
    }
    fclose(file);

    jobject buffer = (*env)->NewDirectByteBuffer(env, bytes, (jlong)size);
    if (clear_exception(env, "wrapping the dex bytes") || buffer == NULL) return NULL;

    jclass class_loader_class = (*env)->FindClass(env, "java/lang/ClassLoader");
    jmethodID get_system_loader =
        (*env)->GetStaticMethodID(env, class_loader_class, "getSystemClassLoader", "()Ljava/lang/ClassLoader;");
    jobject parent = (*env)->CallStaticObjectMethod(env, class_loader_class, get_system_loader);
    if (clear_exception(env, "ClassLoader.getSystemClassLoader")) return NULL;

    jclass loader_class = (*env)->FindClass(env, "dalvik/system/InMemoryDexClassLoader");
    if (clear_exception(env, "finding InMemoryDexClassLoader") || loader_class == NULL) return NULL;
    jmethodID constructor =
        (*env)->GetMethodID(env, loader_class, "<init>", "(Ljava/nio/ByteBuffer;Ljava/lang/ClassLoader;)V");
    jobject loader = (*env)->NewObject(env, loader_class, constructor, buffer, parent);
    if (clear_exception(env, "loading the agent dex") || loader == NULL) return NULL;

    jmethodID load_class =
        (*env)->GetMethodID(env, class_loader_class, "loadClass", "(Ljava/lang/String;)Ljava/lang/Class;");
    jobject bootstrap = (*env)->CallObjectMethod(
        env, loader, load_class, (*env)->NewStringUTF(env, "dev.voly.agent.Bootstrap"));
    if (clear_exception(env, "loading dev.voly.agent.Bootstrap") || bootstrap == NULL) return NULL;
    return (jclass)(*env)->NewGlobalRef(env, bootstrap);
}

// The emulator's opt-in network observer uses one JVMTI breakpoint. No
// bytecode changes, no global method entry/exit tracing, no TLS or socket
// hooks. OkHttp constructs a fresh list of interceptors per call. At the
// start of proceed() the Java side can add a normal application interceptor
// to that list, including for clients created before the agent attached.
static void JNICALL on_proceed(jvmtiEnv *ti, JNIEnv *env, jthread thread,
                               jmethodID method, jlocation location) {
    (void)method;
    (void)location;
    if ((*env)->ExceptionCheck(env)) return;
    jobject chain = NULL;
    if ((*ti)->GetLocalInstance(ti, thread, 0, &chain) == JVMTI_ERROR_NONE && chain) {
        (*env)->CallStaticVoidMethod(env, g_bootstrap, g_observe_call, chain);
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
        (*env)->DeleteLocalRef(env, chain);
    }
}

static void watch_okhttp(jvmtiEnv *ti, jclass cls) {
    char *signature = NULL;
    if ((*ti)->GetClassSignature(ti, cls, &signature, NULL) != JVMTI_ERROR_NONE || !signature) return;
    int target = !strcmp(signature, "Lokhttp3/internal/http/RealInterceptorChain;");
    (*ti)->Deallocate(ti, (unsigned char *)signature);
    if (!target) return;
    jint count = 0;
    jmethodID *methods = NULL;
    if ((*ti)->GetClassMethods(ti, cls, &count, &methods) != JVMTI_ERROR_NONE) return;
    for (int i = 0; i < count; i++) {
        char *name = NULL, *type = NULL;
        if ((*ti)->GetMethodName(ti, methods[i], &name, &type, NULL) != JVMTI_ERROR_NONE) continue;
        int match = name && type && !strcmp(name, "proceed") &&
                    !strcmp(type, "(Lokhttp3/Request;)Lokhttp3/Response;");
        if (name) (*ti)->Deallocate(ti, (unsigned char *)name);
        if (type) (*ti)->Deallocate(ti, (unsigned char *)type);
        if (match) {
            jvmtiError result = (*ti)->SetBreakpoint(ti, methods[i], 0);
            LOGI("OkHttp observer registration: %d", result);
            if (result == JVMTI_ERROR_NONE || result == JVMTI_ERROR_DUPLICATE) {
                (*ti)->SetEventNotificationMode(ti, JVMTI_DISABLE, JVMTI_EVENT_CLASS_PREPARE, NULL);
            }
            break;
        }
    }
    if (methods) (*ti)->Deallocate(ti, (unsigned char *)methods);
}

static void JNICALL on_class_prepare(jvmtiEnv *ti, JNIEnv *env, jthread thread, jclass cls) {
    (void)env;
    (void)thread;
    watch_okhttp(ti, cls);
}

static void install_observer(JavaVM *vm, JNIEnv *env) {
    if (g_network_jvmti || g_peer_observer) return;
    g_observe_call = (*env)->GetStaticMethodID(env, g_bootstrap, "observeCall", "(Ljava/lang/Object;)V");
    if (clear_exception(env, "resolving observeCall") || !g_observe_call) return;
    jvmtiEnv *ti = NULL;
    if ((*vm)->GetEnv(vm, (void **)&ti, JVMTI_VERSION_1_2) != JNI_OK || !ti) return;
    jvmtiCapabilities caps = {0};
    caps.can_generate_breakpoint_events = 1;
    caps.can_access_local_variables = 1;
    jvmtiEventCallbacks callbacks = {0};
    callbacks.Breakpoint = on_proceed;
    callbacks.ClassPrepare = on_class_prepare;
    if ((*ti)->AddCapabilities(ti, &caps) != JVMTI_ERROR_NONE ||
        (*ti)->SetEventCallbacks(ti, &callbacks, sizeof(callbacks)) != JVMTI_ERROR_NONE ||
        (*ti)->SetEventNotificationMode(ti, JVMTI_ENABLE, JVMTI_EVENT_BREAKPOINT, NULL) != JVMTI_ERROR_NONE ||
        (*ti)->SetEventNotificationMode(ti, JVMTI_ENABLE, JVMTI_EVENT_CLASS_PREPARE, NULL) != JVMTI_ERROR_NONE) {
        (*ti)->DisposeEnvironment(ti);
        LOGI("OkHttp observer unavailable on this runtime");
        return;
    }
    g_network_jvmti = ti;
    jint count = 0;
    jclass *classes = NULL;
    if ((*ti)->GetLoadedClasses(ti, &count, &classes) != JVMTI_ERROR_NONE) return;
    for (int i = 0; i < count; i++) {
        watch_okhttp(ti, classes[i]);
        (*env)->DeleteLocalRef(env, classes[i]);
    }
    if (classes) (*ti)->Deallocate(ti, (unsigned char *)classes);
}

// Android 16 can load --attach-agent-bind twice in different linker
// namespaces, first in the system and then in the app. The C globals are
// distinct. Reuse only our already initialized, in-memory bootstrap with the
// *same random launch socket*, so the app gets one listener, breakpoint and
// history, including when a later attach comes through the app namespace.
static jclass launch_peer(JavaVM *vm, JNIEnv *env, const char *socket) {
    jvmtiEnv *ti = NULL;
    if (!socket || (*vm)->GetEnv(vm, (void **)&ti, JVMTI_VERSION_1_2) != JNI_OK || !ti) return NULL;
    jclass memory_loader = (*env)->FindClass(env, "dalvik/system/InMemoryDexClassLoader");
    jint count = 0;
    jclass *classes = NULL;
    jclass peer = NULL;
    if (!clear_exception(env, "finding agent loader") && memory_loader &&
        (*ti)->GetLoadedClasses(ti, &count, &classes) == JVMTI_ERROR_NONE) {
        for (int i = 0; i < count; i++) {
            jclass cls = classes[i];
            char *signature = NULL;
            if (!peer && (*ti)->GetClassSignature(ti, cls, &signature, NULL) == JVMTI_ERROR_NONE) {
                int candidate = !strcmp(signature, "Ldev/voly/agent/Bootstrap;");
                (*ti)->Deallocate(ti, (unsigned char *)signature);
                jint state = 0;
                jobject loader = NULL;
                if (candidate && (*ti)->GetClassStatus(ti, cls, &state) == JVMTI_ERROR_NONE &&
                    (state & JVMTI_CLASS_STATUS_INITIALIZED) &&
                    (*ti)->GetClassLoader(ti, cls, &loader) == JVMTI_ERROR_NONE &&
                    loader && (*env)->IsInstanceOf(env, loader, memory_loader)) {
                    jfieldID id = (*env)->GetStaticFieldID(env, cls, "launchSocket", "Ljava/lang/String;");
                    jstring name = id ? (jstring)(*env)->GetStaticObjectField(env, cls, id) : NULL;
                    const char *value = name ? (*env)->GetStringUTFChars(env, name, NULL) : NULL;
                    if (value && !strcmp(value, socket)) peer = (*env)->NewGlobalRef(env, cls);
                    if (value) (*env)->ReleaseStringUTFChars(env, name, value);
                    if (name) (*env)->DeleteLocalRef(env, name);
                    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
                }
                if (loader) (*env)->DeleteLocalRef(env, loader);
            }
            (*env)->DeleteLocalRef(env, cls);
        }
        if (classes) (*ti)->Deallocate(ti, (unsigned char *)classes);
    }
    if (memory_loader) (*env)->DeleteLocalRef(env, memory_loader);
    (*ti)->DisposeEnvironment(ti);
    return peer;
}

static jint start_agent(JavaVM *vm, const char *options) {
    JNIEnv *env = NULL;
    if ((*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6) != JNI_OK) {
        if ((*vm)->AttachCurrentThread(vm, &env, NULL) != JNI_OK || env == NULL) {
            LOGE("no JNI environment");
            return JNI_ERR;
        }
    }
    if (options == NULL) options = "";

    if (g_bootstrap == NULL) {
        char *launch = option_value(options, "launch");
        if (launch && !strcmp(launch, "1")) {
            char *socket = option_value(options, "socket");
            g_bootstrap = launch_peer(vm, env, socket);
            free(socket);
        }
        free(launch);
        if (g_bootstrap) {
            g_peer_observer = 1;
            LOGI("reusing launch agent");
            return JNI_OK;
        }
        allow_hidden_apis(env);
        char *dex_path = option_value(options, "dex");
        if (dex_path == NULL) {
            LOGE("no dex= option");
            return JNI_ERR;
        }
        g_bootstrap = load_bootstrap(env, dex_path);
        free(dex_path);
        if (g_bootstrap == NULL) return JNI_ERR;
    }

    jmethodID start = (*env)->GetStaticMethodID(env, g_bootstrap, "start", "(Ljava/lang/String;)V");
    if (clear_exception(env, "resolving Bootstrap.start") || start == NULL) return JNI_ERR;
    (*env)->CallStaticVoidMethod(env, g_bootstrap, start, (*env)->NewStringUTF(env, options));
    if (clear_exception(env, "Bootstrap.start")) return JNI_ERR;
    jmethodID enabled = (*env)->GetStaticMethodID(env, g_bootstrap, "networkEnabled", "()Z");
    if (!clear_exception(env, "resolving networkEnabled") && enabled) {
        jboolean active = (*env)->CallStaticBooleanMethod(env, g_bootstrap, enabled);
        if (!clear_exception(env, "networkEnabled") && active) install_observer(vm, env);
    }
    LOGI("agent started");
    return JNI_OK;
}

JNIEXPORT jint JNICALL Agent_OnAttach(JavaVM *vm, char *options, void *reserved) {
    (void)reserved;
    return start_agent(vm, options);
}

JNIEXPORT jint JNICALL Agent_OnLoad(JavaVM *vm, char *options, void *reserved) {
    (void)reserved;
    return start_agent(vm, options);
}
