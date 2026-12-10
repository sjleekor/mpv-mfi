-- "mpv (mfi)": opens videos from Finder in Homebrew mpv, so ~/.config/mpv
-- (mfi.lua frame interpolation) applies. Built by scripts/install-app.sh,
-- which replaces @MPV@ with the mpv path and @VSGLOB@ with a glob for
-- VapourSynth's libvsscript.dylib.
--
-- Finder hands files to an app as an "open" Apple Event, not as arguments,
-- hence an AppleScript applet rather than a shell script.

property mpvPath : "@MPV@"
-- mpv looks for libvapoursynth-script.dylib, a name Homebrew does not
-- install; VSSCRIPT_PATH points it at the real library. Apps started from
-- Finder do not read shell profiles, so set it here. A glob, so it survives
-- Python version changes.
property vsGlob : "@VSGLOB@"

on open theItems
	set args to ""
	repeat with f in theItems
		set args to args & " " & quoted form of POSIX path of f
	end repeat
	launchMpv(args)
end open

-- Double-clicking the app opens an empty mpv window (drop files on it).
on run
	launchMpv("")
end run

on launchMpv(args)
	set logFile to quoted form of (POSIX path of (path to library folder from user domain) & "Logs/mpv-mfi.log")
	-- Backgrounded with its output redirected, so the applet returns at once.
	set env to "for f in " & vsGlob & "; do [ -f \"$f\" ] && export VSSCRIPT_PATH=\"$f\"; done; "
	do shell script env & quoted form of mpvPath & " --player-operation-mode=pseudo-gui --" & args & " >> " & logFile & " 2>&1 &"
end launchMpv
