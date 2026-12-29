#!/bin/bash
# Render City Lights and Lanternfall with the app's SwiftUI views and isolated preview data.
set -euo pipefail
cd "$(dirname "$0")/../app"
export CONCEPTSTUDIO_MANUAL_EXECUTABLE="${1:?Pass the staged executable}"
work="${2:?Pass a new working directory}"
export CONCEPTSTUDIO_PREVIEW_OUTPUT="$work/screens"
export CONCEPTSTUDIO_PREVIEW_MOVIES="$work/movies"
export CONCEPTSTUDIO_RENDER_PREVIEWS=1 CONCEPTSTUDIO_MANUAL=1
mkdir "$work/screens" "$work/movies"
source_image=Sources/ConceptStudio/Resources/Demo/images/rooftop.jpg
# One photograph, three framings and two inserts. Each clip lasts 124 frames.
for spec in skyline:576:324:944:120 rooftop:1536:864:0:0 close:1280:720:36:12 third:1088:612:54:34 railing:544:306:974:730; do
    name="$work/movies/${spec%%:*}"
    ffmpeg -nostdin -loglevel error -framerate 24 -loop 1 -i "$source_image" -frames:v 124 \
        -vf "crop=${spec#*:},scale=1024:576:flags=lanczos,setsar=1" -pix_fmt yuv420p -c:v libx264 \
        -preset veryfast -crf 15 "$name.mp4"
    ffmpeg -nostdin -loglevel error -i "$name.mp4" -frames:v 1 "$name.frame-0.png"
done

# The advanced figures show Lanternfall. Its cavern plays as a still, like the City Lights clips.
cp docs/manual/lanternfall/*.jpg "$work/movies/"
ffmpeg -nostdin -loglevel error -framerate 24 -loop 1 -i docs/manual/lanternfall/cavern.jpg -frames:v 124 \
    -vf setsar=1 -pix_fmt yuv420p -c:v libx264 -preset veryfast -crf 15 "$work/movies/cavern.mp4"

swift build --build-tests
products="$(swift build --show-bin-path)"
tests="$products/ConceptStudioTests.xctest/Contents/MacOS/ConceptStudioTests"
# Pass the locale to the test host itself. SwiftUI's environment alone does not set currency formatting.
helper="$(dirname "$(xcrun --find swift)")/../libexec/swift/pm/swiftpm-testing-helper"
developer="$(xcode-select -p)/Platforms/MacOSX.platform/Developer"
export DYLD_FRAMEWORK_PATH="$developer/Library/Frameworks:$products"
export DYLD_LIBRARY_PATH="$developer/usr/lib:$products"
"$helper" --test-bundle-path "$tests" -AppleLocale en_US -AppleLanguages '(en-US)' \
    --filter PreviewRenderTests/manualScreens "$tests" --testing-library swift-testing

# Keep the example unlinked so the reader can practise Add screenplay… on the same script as the figures.
cp "Tests/Fixtures/Screenplay/City Lights.fountain" "$work/screens/City Lights/"
