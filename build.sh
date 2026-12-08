#!/bin/bash
set -euo pipefail
project="$(cd "$(dirname "$0")" && pwd)"
name="超级剪贴板"
install="/Applications/$name.app"
stage="$(mktemp -d "$project/.build.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
bundle="$stage/$name.app"
icons="$stage/AppIcon.iconset"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources" "$icons"
swift - "$icons" <<'SWIFT'
import AppKit
import ImageIO
import UniformTypeIdentifiers
let dir=URL(fileURLWithPath:CommandLine.arguments[1])
for base in [16,32,128,256,512] {
    for scale in [1,2] {
        let px=base*scale
        let space=CGColorSpace(name:CGColorSpace.sRGB)!
        let ctx=CGContext(data:nil,width:px,height:px,bitsPerComponent:8,bytesPerRow:0,space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.scaleBy(x:CGFloat(px)/1024,y:CGFloat(px)/1024)
        func color(_ r:CGFloat,_ g:CGFloat,_ b:CGFloat)->CGColor { CGColor(srgbRed:r,green:g,blue:b,alpha:1) }
        func rect(_ x:CGFloat,_ y:CGFloat,_ w:CGFloat,_ h:CGFloat,_ radius:CGFloat)->CGPath {
            CGPath(roundedRect:CGRect(x:x,y:y,width:w,height:h),cornerWidth:radius,cornerHeight:radius,transform:nil)
        }
        func fill(_ path:CGPath,_ c:CGColor) { ctx.setFillColor(c);ctx.addPath(path);ctx.fillPath() }
        func gradient(_ path:CGPath,_ a:CGColor,_ b:CGColor,_ top:CGFloat,_ bottom:CGFloat) {
            ctx.saveGState();ctx.addPath(path);ctx.clip()
            let g=CGGradient(colorsSpace:space,colors:[a,b] as CFArray,locations:[0,1])!
            ctx.drawLinearGradient(g,start:CGPoint(x:512,y:top),end:CGPoint(x:512,y:bottom),options:[.drawsBeforeStartLocation,.drawsAfterEndLocation]);ctx.restoreGState()
        }
        gradient(rect(72,72,880,880,202),color(0.23,0.30,0.39),color(0.07,0.10,0.16),952,72)
        fill(rect(252,184,520,612,76),color(0.09,0.13,0.19))
        gradient(rect(262,198,500,597,62),color(0.94,0.97,1),color(0.66,0.74,0.83),795,198)
        gradient(rect(383,723,258,106,38),color(1,1,1),color(0.43,0.53,0.64),829,723)
        fill(rect(344,576,336,29,14),color(0.31,0.39,0.49))
        fill(rect(344,482,268,29,14),color(0.40,0.49,0.58))
        fill(rect(344,388,301,29,14),color(0.43,0.53,0.62))
        let suffix=scale==2 ? "@2x" : ""
        let url=dir.appendingPathComponent("icon_\(base)x\(base)\(suffix).png")
        let d=CGImageDestinationCreateWithURL(url as CFURL,UTType.png.identifier as CFString,1,nil)!
        CGImageDestinationAddImage(d,ctx.makeImage()!,nil); precondition(CGImageDestinationFinalize(d))
    }
}
SWIFT
iconutil -c icns "$icons" -o "$bundle/Contents/Resources/AppIcon.icns"
if [[ -f "$project/releases/超级剪贴板助手.apk" ]]; then
  cp "$project/releases/超级剪贴板助手.apk" "$bundle/Contents/Resources/SuperClipboardHelper.apk"
fi
ARCH="${ARCH:-$(uname -m)}"
FRAMEWORKS=(-framework AppKit -framework SwiftUI -framework Carbon -framework Vision -framework CoreImage
  -framework AVKit -framework AVFoundation -framework PDFKit -framework Quartz -framework Network
  -framework NaturalLanguage -framework Charts -framework ServiceManagement -lsqlite3)
compile_arch() {
  local arch="$1"
  local out="$2"
  swiftc -O -swift-version 5 -warnings-as-errors -target "${arch}-apple-macosx14.0" \
    "${FRAMEWORKS[@]}" "$project"/Sources/*.swift -o "$out"
}
if [[ "$ARCH" == "universal" ]]; then
  compile_arch arm64 "$stage/SuperClipboard-arm64"
  compile_arch x86_64 "$stage/SuperClipboard-x86_64"
  lipo -create -output "$bundle/Contents/MacOS/SuperClipboard" \
    "$stage/SuperClipboard-arm64" "$stage/SuperClipboard-x86_64"
else
  compile_arch "$ARCH" "$bundle/Contents/MacOS/SuperClipboard"
fi
cat > "$bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
<key>CFBundleDisplayName</key><string>超级剪贴板</string>
<key>CFBundleName</key><string>超级剪贴板</string>
<key>CFBundleExecutable</key><string>SuperClipboard</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleIdentifier</key><string>com.qingda.superclipboard</string>
<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
<key>NSPasteboardUsageDescription</key><string>保存你复制的内容，方便检索和再次粘贴。</string>
<key>NSDesktopFolderUsageDescription</key><string>用于预览你在剪贴板中复制的桌面文件。</string>
<key>NSDocumentsFolderUsageDescription</key><string>用于预览你在剪贴板中复制的文稿文件。</string>
<key>NSDownloadsFolderUsageDescription</key><string>用于预览你在剪贴板中复制的下载文件。</string>
<key>NSLocalNetworkUsageDescription</key><string>用于同局域网下手机与多台电脑之间的跨端剪贴板自动发现与同步。</string>
<key>NSBonjourServices</key><array><string>_superclip._tcp</string></array>
<key>UTExportedTypeDeclarations</key><array><dict>
<key>UTTypeIdentifier</key><string>com.qingda.superclipboard.backup</string>
<key>UTTypeDescription</key><string>超级剪贴板备份</string>
<key>UTTypeConformsTo</key><array><string>com.apple.package</string></array>
<key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>scbackup</string></array></dict>
</dict></array>
</dict></plist>
PLIST
plutil -lint "$bundle/Contents/Info.plist"
SIGN_ID="${CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_ID" ]] && security find-identity -v -p codesigning 2>/dev/null | grep -Fq '"SuperClipboardDev"'; then
  SIGN_ID="SuperClipboardDev"
fi
if [[ -n "$SIGN_ID" ]]; then
  echo "Signing with certificate: $SIGN_ID"
  codesign --force --sign "$SIGN_ID" "$bundle"
else
  codesign --force --sign - "$bundle"
fi
codesign --verify --strict "$bundle"
if [[ "${SKIP_INSTALL:-0}" == "1" ]]; then
  echo "Build & codesign succeeded ($ARCH, SKIP_INSTALL=1)"
  exit 0
fi
if [[ -e "$install" ]]; then
  [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$install/Contents/Info.plist")" == com.qingda.superclipboard ]] || { echo "Installation path belongs to another app" >&2; exit 1; }
  while read -r pid; do
    [[ -n "$pid" ]] || continue
    kill -TERM "$pid"
    for attempt in {1..40}; do kill -0 "$pid" 2>/dev/null || break; sleep .1; done
    if kill -0 "$pid" 2>/dev/null; then echo "Existing app is still running" >&2; exit 1; fi
  done < <(pgrep -f "/$name\.app/Contents/MacOS/SuperClipboard" || true)
  mv "$install" "$stage/previous.app"
fi
if ! ditto "$bundle" "$install"; then
  rm -rf "$install"
  [[ ! -d "$stage/previous.app" ]] || mv "$stage/previous.app" "$install"
  exit 1
fi
xattr -dr com.apple.quarantine "$install" 2>/dev/null || true
echo "Installed $install"
if [[ "${AUTO_LAUNCH:-0}" == "1" ]]; then
  open "$install"
  echo "Launched $install"
fi

