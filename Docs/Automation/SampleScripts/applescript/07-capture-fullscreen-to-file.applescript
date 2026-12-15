-- This sample allows replacement. Set overwrite to false to preserve a file created during export.
set outputPath to ((path to downloads folder as text) & "fullscreen.png")
set outputPOSIXPath to POSIX path of outputPath

tell application id "com.oontz.SnipSnipSnip"
    capture fullscreen given display:"current", outputPath:outputPOSIXPath, format:"png", overwrite:true
end tell
