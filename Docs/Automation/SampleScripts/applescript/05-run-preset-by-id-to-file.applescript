-- This sample allows replacement. Set overwrite to false to preserve a file created during export.
set outputPath to ((path to downloads folder as text) & "preset-capture.png")
set outputPOSIXPath to POSIX path of outputPath

tell application id "com.oontz.SnipSnipSnip"
    run capture preset given id:"00000000-0000-0000-0000-000000000000", outputPath:outputPOSIXPath, format:"png", overwrite:true
end tell
