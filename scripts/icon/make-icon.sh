#!/bin/sh
# Builds the app icon (Sources/App/Resources/AppIcon.icon, the Icon Composer
# format macOS 27 uses) from the terrain rendered by scripts/icon/render.swift
# and the letter K drawn by scripts/icon/letter.swift. Both are our own
# artwork; only Apple tools are used.
#   scripts/icon/make-icon.sh
# Rerun after changing the shader; the build compiles the .icon with actool.
set -eu
cd "$(dirname "$0")/../.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
ICON=Sources/App/Resources/AppIcon.icon
WORK=.build/icon
mkdir -p "$WORK" "$ICON/Assets"

swift scripts/icon/render.swift "$WORK/terrain-2048.png" 2048
sips -z 1024 1024 "$WORK/terrain-2048.png" --out "$ICON/Assets/terrain.png" >/dev/null
swift scripts/icon/letter.swift "$ICON/Assets/letter-k.png" 1024

# Two groups, front first: the K in clear Liquid Glass (a 55% white body,
# translucent, with specular edges, so the river shows through it), over
# the full-bleed terrain, which is opaque artwork and so not glass. The system masks the
# icon to its shape and adds the edge highlight.
cat > "$ICON/icon.json" <<'JSON'
{
  "fill" : {
    "solid" : "srgb:0.03000,0.16000,0.29000,1.00000"
  },
  "groups" : [
    {
      "layers" : [
        {
          "glass" : true,
          "image-name" : "letter-k.png",
          "name" : "letter-k",
          "opacity" : 0.55
        }
      ],
      "shadow" : {
        "kind" : "neutral",
        "opacity" : 0.5
      },
      "specular" : true,
      "translucency" : {
        "enabled" : true,
        "value" : 0.9
      }
    },
    {
      "layers" : [
        {
          "glass" : false,
          "image-name" : "terrain.png",
          "name" : "terrain"
        }
      ],
      "shadow" : {
        "kind" : "neutral",
        "opacity" : 0.5
      },
      "translucency" : {
        "enabled" : false,
        "value" : 0.5
      }
    }
  ],
  "supported-platforms" : {
    "squares" : [
      "macOS"
    ]
  }
}
JSON
# A preview with the real glass, rendered by Icon Composer's own tool.
ICTOOL="$DEVELOPER_DIR/../Applications/Icon Composer.app/Contents/Executables/ictool"
if [ -x "$ICTOOL" ]; then
  "$ICTOOL" "$ICON" --export-image --output-file "$WORK/preview.png" --platform macOS --rendition Default \
    --width 1024 --height 1024 --scale 1 --design-generation 27 >/dev/null
  echo "Preview: $WORK/preview.png"
fi
echo "Wrote $ICON"
