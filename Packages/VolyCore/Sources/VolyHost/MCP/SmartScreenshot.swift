import Foundation
import ImageIO
import UniformTypeIdentifiers
import VolyModels
import VolyCodables
import VolyProtocol

extension MCPToolbox {
    func smartScreenshot(_ args: Arguments, _ app: MCPApp) async throws -> MCPToolResult {
        let id = try args.viewID("view")
        let request = ScreenDescriptionRequest(rootID: id, checkLayout: false)
        let before = try await describeScreen(request, in: app)
        guard case .screenshot(let shot) = try await send(.captureScreenshot(id.map(ScreenshotTarget.view) ?? .application), to: app) else {
            throw ToolError("Cannot capture the app.")
        }
        let after = try await describeScreen(request, in: app)
        let beforeViews = before.labViews
        let afterViews = after.labViews
        guard before.screenSize == after.screenSize, !after.isTruncated,
              beforeViews.map(\.id) == afterViews.map(\.id),
              beforeViews.map(\.frame) == afterViews.map(\.frame),
              beforeViews.map(\.presentationFrame) == afterViews.map(\.presentationFrame),
              zip(beforeViews, afterViews).allSatisfy({ a, b in
                  a.className == b.className && a.text == b.text && a.placeholder == b.placeholder && a.value == b.value
                      && a.accessibilityLabel == b.accessibilityLabel
                      && a.state == b.state && a.accessibilityElements == b.accessibilityElements
              }) else {
            throw ToolError("Screen changed during capture. Try again after layout settles.")
        }
        var masks = Set<ObjectID>()
        if let ids = args.raw["mask_ids"] {
            guard let array = ids.arrayValue else { throw ToolError("mask_ids needs an array of view IDs.") }
            for value in array {
                guard let number = value.intValue, number > 0 else { throw ToolError("Invalid mask ID.") }
                masks.insert(ObjectID(number))
            }
        }
        let export = try SmartScreenshot.make(before, shot: shot, selected: id, maskText: args.bool("mask_text") ?? true,
                                              masks: masks, unit: app.platform == .android ? "dp" : "pt")
        return .report("Offline HTML with \(export.count) frames and \(export.maskCount) masked regions. Save structuredContent.html as a .html file. Review before sharing. Images and custom-drawn data may still identify users.",
                       data: ["html": .string(export.html), "count": .int(Int64(export.count)), "masked": .int(Int64(export.maskCount))])
    }
}

struct SmartScreenshot {
    let html: String
    let count: Int
    let maskCount: Int

    struct Region: Encodable {
        let name: String
        let frame: CGRectCodable
        let style: String
    }

    static func make(_ screen: ScreenDescription, shot: ScreenshotImage, selected: ObjectID?,
                     maskText: Bool, masks: Set<ObjectID>, unit: String) throws -> Self {
        guard !screen.isTruncated, let root = screen.roots.first, selected == nil || selected == root.id else {
            throw ToolError("Cannot export a partial tree. Select a smaller subtree.")
        }
        let area = selected == nil ? CGRect(origin: .zero, size: screen.screenSize.cg) : root.frame.cg
        let nodes = screen.labViews
        guard area.width > 0, area.height > 0, masks.isSubset(of: Set(nodes.map(\.id))) else {
            throw ToolError("A requested mask or the capture bounds could not be found.")
        }
        var boxes: [CGRect] = []
        var maskedFrames = Set<CGRectCodable>()
        func mask(_ frame: CGRectCodable) {
            let visible = frame.cg.intersection(area)
            guard !visible.isEmpty, maskedFrames.insert(CGRectCodable(visible)).inserted else { return }
            boxes.append(visible.offsetBy(dx: -area.minX, dy: -area.minY))
        }
        var regions: [Region] = []
        for item in nodes {
            let name = item.className
            let sensitive = item.state.contains("secure") || name.contains("TextField") || name.contains("EditText")
                || masks.contains(item.id)
            // The model can already be outside the screenshot while the presentation
            // layer or an accessibility child is still visible in window coordinates.
            if sensitive || (maskText && (item.text != nil || item.placeholder != nil || item.value != nil || item.accessibilityLabel != nil)) {
                mask(item.frame)
                if let presentation = item.presentationFrame { mask(presentation) }
            }
            if maskText || sensitive {
                for ax in item.accessibilityElements ?? [] { mask(ax.frame) }
            }
            let clipped = item.frame.cg.intersection(area)
            guard !clipped.isEmpty else { continue }
            let local = clipped.offsetBy(dx: -area.minX, dy: -area.minY)
            let style = [item.font, item.textColor, item.backgroundColor, item.cornerRadius.map { "radius \(ScreenDescriptionFormatter.number($0))" }]
                .compactMap { $0 }.joined(separator: " · ")
            regions.append(Region(name: sensitive ? "Masked" : name, frame: CGRectCodable(local), style: sensitive ? "" : style))
        }
        guard !regions.isEmpty else { throw ToolError("Nothing visible to measure.") }
        // Bake masks into new pixels. The page never receives the original PNG,
        // app content strings, defaults, source paths, or accessibility identifiers.
        let png = try maskedPNG(shot.png, area: area, masks: boxes)
        let payload = try JSONEncoder().encode(regions).base64EncodedString()
        let html = #"""
        <!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; script-src 'unsafe-inline'">
        <title>Voly · Inspect screenshot</title>
        <style>
        *{box-sizing:border-box}body{margin:0;background:#14151a;color:#edf0f6;font:14px/1.5 system-ui}
        main{max-width:980px;margin:auto;display:grid;grid-template-columns:minmax(250px,1fr) minmax(250px,1fr);gap:24px;padding:20px}
        aside{position:sticky;top:12px;align-self:start}h1{margin:0;font-size:20px}p{color:#acb3c5}
        figure{margin:0;position:relative;align-self:start}img{width:100%;display:block}
        i{position:absolute;pointer-events:none;outline:2px solid #3187ff;background:#3187ff18}i+i{outline-color:#ffac42;background:#ffac4222}
        select,button{width:100%;padding:9px;background:#282a34;border:1px solid #464955;border-radius:8px;color:inherit;margin:4px 0}
        output{display:block;white-space:pre-wrap;overflow-wrap:anywhere;margin:12px 0;font:13px/1.7 ui-monospace,monospace}
        @media(max-width:600px){main{display:flex;flex-direction:column}aside{position:static;width:100%}figure{width:100%}}
        </style>
        <main><figure><img alt="Captured app area" src="data:image/png;base64,\#(png.base64EncodedString())"><i hidden></i><i hidden></i></figure>
        <aside><h1>Voly · Inspect screenshot</h1><p>Pick two views to measure their visible bounds. Use the lists for nested views.</p>
        <label>First view<select></select></label><label>Second view<select></select></label>
        <output aria-live="polite"></output><button>Clear selection</button><p>Offline snapshot · \#(boxes.count) masked regions</p></aside></main>
        <script>
        const rows=JSON.parse(new TextDecoder().decode(Uint8Array.from(atob('\#(payload)'),c=>c.charCodeAt(0)))),
         w=\#(area.width),h=\#(area.height),unit='\#(unit)',menus=[...document.querySelectorAll('select')],marks=document.querySelectorAll('i'),
         fmt=n=>Number(n.toFixed(2)),img=document.querySelector('img');let next=0;
        function draw(){
          const result=[],chosen=menus.map((m,j)=>{
           const item=rows[+m.value],box=marks[j];box.hidden=!item;if(!item)return;
           const f=item.frame;Object.assign(box.style,{left:f.x/w*100+'%',top:f.y/h*100+'%',width:f.width/w*100+'%',height:f.height/h*100+'%'});
           result.push(item.name+'\n'+[f.x,f.y,f.width,f.height].map(fmt).join('  ')+' '+unit+'\n'+item.style);return f;
          });
          const [a,b]=chosen;if(a&&b){
           const gap=(x,l,y,k)=>Math.max(0,x-y-k,y-x-l);
           result.push('Gap X '+fmt(gap(a.x,a.width,b.x,b.width))+' · Y '+fmt(gap(a.y,a.height,b.y,b.height))+' '+unit,
             'Left Δ '+fmt(b.x-a.x)+' · Top Δ '+fmt(b.y-a.y)+' '+unit,
             'Right Δ '+fmt(b.x+b.width-a.x-a.width)+' · Bottom Δ '+fmt(b.y+b.height-a.y-a.height)+' '+unit)}
          document.querySelector('output').textContent=result.join('\n\n');
        }
        menus.forEach((m,i)=>{m.add(new Option('Choose a view','-1'));rows.forEach((r,k)=>m.add(new Option((k+1)+' · '+r.name,k)));m.onchange=()=>{next=1-i;draw()}});
        img.onclick=e=>{const rect=img.getBoundingClientRect(),x=(e.clientX-rect.left)*w/rect.width,y=(e.clientY-rect.top)*h/rect.height;
          let match=-1,size=Infinity;rows.forEach(({frame:f},i)=>{if(x>=f.x&&x<=f.x+f.width&&y>=f.y&&y<=f.y+f.height&&f.width*f.height<=size){size=f.width*f.height;match=i}});
          if(match>=0){menus[next].value=match;next=1-next;draw()}};
        document.querySelector('button').onclick=()=>{menus.forEach(m=>m.value=-1);next=0;draw()};
        </script></html>
        """#
        return Self(html: html, count: regions.count, maskCount: boxes.count)
    }

    private static func maskedPNG(_ png: Data, area: CGRect, masks: [CGRect]) throws -> Data {
        let error = ToolError("Unable to align screenshot with view frames. Check orientation and transforms.")
        guard let fitted = MCPImage.fit(png: png, maxDimension: 3072),
              let source = CGImageSourceCreateWithData(fitted.png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw error }
        let width = CGFloat(image.width), height = CGFloat(image.height)
        guard abs(width - height * area.width / area.height) < max(4, width * 0.02) else { throw error }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 0.23, green: 0.26, blue: 0.32, alpha: 1)
        for mask in masks {
            let rect = CGRect(x: mask.minX * width / area.width, y: height - mask.maxY * height / area.height,
                              width: mask.width * width / area.width, height: mask.height * height / area.height)
            context.fill(rect.insetBy(dx: -2, dy: -2).integral)
        }
        let output = NSMutableData()
        guard let result = context.makeImage(),
              let dest = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { throw error }
        CGImageDestinationAddImage(dest, result, nil)
        guard CGImageDestinationFinalize(dest) else { throw error }
        return output as Data
    }
}
