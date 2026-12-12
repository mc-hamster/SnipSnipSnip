-- The Private screenshot stays open. Save or discard it before the next unattended new capture.
set outputPath to ((path to downloads folder as text) & "private-capture.png")
set outputPOSIXPath to POSIX path of outputPath

tell application id "com.oontz.SnipSnipSnip"
    capture fullscreen given display:"current", privateCapture:true, outputPath:outputPOSIXPath, format:"png", overwrite:true
end tell
