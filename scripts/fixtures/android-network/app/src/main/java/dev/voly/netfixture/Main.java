package dev.voly.netfixture;

import android.app.Activity;
import android.os.Bundle;
import android.widget.TextView;

public final class Main extends Activity {
    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        TextView message = new TextView(this);
        message.setText("Voly network test\nLoopback HTTP requests in progress");
        setContentView(message);
    }
}
