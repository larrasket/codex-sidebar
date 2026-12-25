-- This applet gives Notification Center a distinct name, icon and sound settings.
use framework "Foundation"
use scripting additions

on run
    set argv to current application's NSProcessInfo's processInfo()'s arguments() as list
    -- Opening the app from an existing banner must not post another banner.
    if (count of argv) is not 6 then return
    if item 2 of argv is not "--notify" then return
    set {heading, contextLine, detail, chime} to items 3 thru 6 of argv
    if chime is "" then
        display notification detail with title heading subtitle contextLine
    else
        display notification detail with title heading subtitle contextLine sound name chime
    end if
end run
