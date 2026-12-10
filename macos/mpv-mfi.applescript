-- "mpv (mfi)": opens videos from Finder in Homebrew mpv, so ~/.config/mpv
-- (mfi.lua frame interpolation) applies. Built by scripts/install-app.sh.
--
-- Finder hands files to an app as an "open" Apple Event, not as arguments,
-- hence an AppleScript applet rather than a shell script. The applet passes
-- the files to mfi-open (Contents/Resources), which sends them to the mpv
-- window this app started, or starts one.

on open theItems
	set args to ""
	repeat with f in theItems
		set args to args & " " & quoted form of POSIX path of f
	end repeat
	openInMpv(args)
end open

-- Double-clicking the app opens an empty mpv window (drop files on it), or
-- leaves the running one as it is.
on run
	openInMpv("")
end run

on openInMpv(args)
	set helper to quoted form of POSIX path of (path to resource "mfi-open")
	set logFile to quoted form of (POSIX path of (path to library folder from user domain) & "Logs/mpv-mfi.log")
	-- Backgrounded with its output redirected, so the applet returns at once.
	do shell script helper & args & " >> " & logFile & " 2>&1 &"
end openInMpv
