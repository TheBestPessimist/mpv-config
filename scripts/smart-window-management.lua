--[[
Resize the window with the keyboard without losing parts of it outside the screen, and remember the window position and width when mpv restarts.
Windows only, needs an mpv build with LuaJIT.

Usage in input.conf (a factor above 1 enlarges the window, a factor below 1 shrinks it):
Ctrl+=  script-message-to smart_window_management scale-window 1.04
Ctrl+-  script-message-to smart_window_management scale-window 0.96

How resizing works:
- It works with and without a loaded video. It does nothing while the window is fullscreen, maximized or minimized.
- The window keeps the aspect ratio of the video. Without a video, it keeps its current aspect ratio.
- When the window is much closer to one side of the screen, that side of the window stays in place. Otherwise the center stays in place. Left/right and top/bottom are decided separately.
  Example: a window in the bottom right corner grows to the left and to the top.
- After that, the window is moved so that no part of it is outside the screen or behind the taskbar.
  Example: when half of the window is outside the right side of the screen, the right side of the window moves to the right side of the screen.
- The window never gets larger than the screen without the taskbar. The video area never gets smaller than about 10% of that height.

How remembering the position and width works:
- When mpv quits, the position and size are saved to POSITION_FILE. When mpv starts, the window opens there with the saved width.
- The saved width changes only when the user resizes the window.
- The height follows from the aspect ratio of the video, so there are no black bars. When the window would be higher than the screen, it gets smaller.
- The side of the window that is close to the screen side is what is saved. So a window in the bottom right corner opens in that corner, also when its size is different.
- When mpv opens or stops a video, mpv changes the window size. The script then moves the window back to its position in the same way.
- When geometry is set in mpv.conf or on the command line, the saved position and width are not used. When only autofit is set, the saved width is not used.

Inspired by mpv.net: https://github.com/mpvnet-player/mpv.net
The resize logic is ported from SetSize, GetHorizontalLocation and GetVerticalLocation in https://github.com/mpvnet-player/mpv.net/blob/main/src/MpvNet.Windows/WinForms/MainForm.cs
]]

local utils = require "mp.utils"
local isFfiLoaded, ffi = pcall(require, "ffi")
if not isFfiLoaded or mp.get_property("platform") ~= "windows" then
    mp.msg.error("This script needs Windows and an mpv build with LuaJIT.")
    return
end

ffi.cdef [[
typedef struct { long left, top, right, bottom; } RECT;
typedef struct { unsigned long cbSize; RECT rcMonitor; RECT rcWork; unsigned long dwFlags; } MONITORINFO;
int GetWindowRect(void* hWnd, RECT* lpRect);
int GetClientRect(void* hWnd, RECT* lpRect);
int IsWindowVisible(void* hWnd);
int IsIconic(void* hWnd);
int IsZoomed(void* hWnd);
int SetWindowPos(void* hWnd, void* hWndInsertAfter, int X, int Y, int cx, int cy, unsigned int uFlags);
void* MonitorFromRect(const RECT* lprc, unsigned long dwFlags);
int GetMonitorInfoW(void* hMonitor, MONITORINFO* lpmi);
long DwmGetWindowAttribute(void* hwnd, unsigned long dwAttribute, void* pvAttribute, unsigned long cbAttribute);
]]
local user32 = ffi.load("user32")
local dwmapi = ffi.load("dwmapi")

local DWMWA_EXTENDED_FRAME_BOUNDS = 9
local MONITOR_DEFAULTTONEAREST = 2
local SWP_NOZORDER_NOACTIVATE = 0x0014

local ANCHOR_START = -1 -- left or top
local ANCHOR_CENTER = 0
local ANCHOR_END = 1 -- right or bottom

local POSITION_FILE = mp.command_native({ "expand-path", "~~cache/smart-window-management.json" })

--[[
Fields:
- horizontalAnchor, verticalAnchor: which part of the window stays in place, one of the ANCHOR_ values
- x, y: the screen coordinates of that part
- width, height: the visible window size
]]
local lastPosition = nil

--[[
The width read from POSITION_FILE, and the width that the window really had after mpv opened it.
They differ when mpv rounds the width, or makes a portrait video smaller to fit on the screen.
]]
local savedWidth = nil
local openedWidth = nil

-- mpv resizes the window when it opens or closes a file. During that time, the window position is not the one the user chose.
local isPositionTrackingPaused = false

local function round(number)
    return math.floor(number + 0.5)
end

local function clamp(number, minimum, maximum)
    return math.max(minimum, math.min(number, maximum))
end

local function getWorkArea(rect)
    local monitorInfo = ffi.new("MONITORINFO")
    monitorInfo.cbSize = ffi.sizeof(monitorInfo)
    user32.GetMonitorInfoW(user32.MonitorFromRect(rect, MONITOR_DEFAULTTONEAREST), monitorInfo)
    return monitorInfo.rcWork
end

-- Return nil when there is no visible window, or when it is minimized, maximized or fullscreen.
local function getNormalWindowOrNil()
    local windowId = mp.get_property_number("window-id")
    if not windowId or mp.get_property_bool("fullscreen") then return nil end

    local handle = ffi.cast("void*", windowId)
    if user32.IsWindowVisible(handle) == 0 or user32.IsIconic(handle) ~= 0 or user32.IsZoomed(handle) ~= 0 then return nil end

    local windowRect, visibleRect, clientRect = ffi.new("RECT"), ffi.new("RECT"), ffi.new("RECT")
    if user32.GetWindowRect(handle, windowRect) == 0 or user32.GetClientRect(handle, clientRect) == 0 then return nil end
    -- Windows adds invisible resize borders to the window rect. We align the visible part to the screen edges.
    if dwmapi.DwmGetWindowAttribute(handle, DWMWA_EXTENDED_FRAME_BOUNDS, visibleRect, ffi.sizeof(visibleRect)) ~= 0 then
        visibleRect = windowRect
    end
    return { handle = handle, windowRect = windowRect, visibleRect = visibleRect, clientRect = clientRect, workArea = getWorkArea(visibleRect) }
end

local function findAnchor(windowStart, windowEnd, areaStart, areaEnd)
    if (areaEnd - areaStart) / (windowEnd - windowStart) < 1.1 then return ANCHOR_CENTER end
    local spaceBefore = windowStart - areaStart
    local spaceAfter = areaEnd - windowEnd
    if spaceBefore * 3 < spaceAfter then return ANCHOR_START end
    if spaceBefore > spaceAfter * 3 then return ANCHOR_END end
    return ANCHOR_CENTER
end

local function toAnchorCoordinate(anchor, windowStart, windowEnd)
    if anchor == ANCHOR_START then return windowStart end
    if anchor == ANCHOR_END then return windowEnd end
    return (windowStart + windowEnd) / 2
end

local function toWindowStart(anchor, anchorCoordinate, size)
    if anchor == ANCHOR_START then return anchorCoordinate end
    if anchor == ANCHOR_END then return anchorCoordinate - size end
    return round(anchorCoordinate - size / 2)
end

local function toPosition(window)
    local rect, area = window.visibleRect, window.workArea
    local horizontalAnchor = findAnchor(rect.left, rect.right, area.left, area.right)
    local verticalAnchor = findAnchor(rect.top, rect.bottom, area.top, area.bottom)
    return {
        horizontalAnchor = horizontalAnchor,
        verticalAnchor = verticalAnchor,
        x = toAnchorCoordinate(horizontalAnchor, rect.left, rect.right),
        y = toAnchorCoordinate(verticalAnchor, rect.top, rect.bottom),
        width = rect.right - rect.left,
        height = rect.bottom - rect.top,
    }
end

local function toVisibleRectInsideWorkArea(position, width, height)
    local left = toWindowStart(position.horizontalAnchor, position.x, width)
    local top = toWindowStart(position.verticalAnchor, position.y, height)
    local area = getWorkArea(ffi.new("RECT", left, top, left + width, top + height))
    left = math.max(area.left, math.min(left, area.right - width))
    top = math.max(area.top, math.min(top, area.bottom - height))
    return ffi.new("RECT", left, top, left + width, top + height), area
end

local function moveAndResizeWindow(window, position, width, height)
    local target = toVisibleRectInsideWorkArea(position, width, height)
    local windowRect, visibleRect = window.windowRect, window.visibleRect
    local left = target.left - (visibleRect.left - windowRect.left)
    local top = target.top - (visibleRect.top - windowRect.top)
    local right = target.right + (windowRect.right - visibleRect.right)
    local bottom = target.bottom + (windowRect.bottom - visibleRect.bottom)
    user32.SetWindowPos(window.handle, nil, left, top, right - left, bottom - top, SWP_NOZORDER_NOACTIVATE)
end

-- Return nil when no video is loaded.
local function getVideoAspectRatioOrNil()
    local params = mp.get_property_native("video-out-params")
    if not params or not params.dw or not params.dh or params.dw <= 0 or params.dh <= 0 then return nil end
    if (params.rotate or 0) % 180 == 90 then return params.dh / params.dw end
    return params.dw / params.dh
end

local function trackPosition()
    if isPositionTrackingPaused then return end
    local window = getNormalWindowOrNil()
    if window then lastPosition = toPosition(window) end
end

local function scaleWindow(factorText)
    local factor = tonumber(factorText)
    if not factor or factor <= 0 then
        mp.msg.error("scale-window needs a positive number, got: " .. tostring(factorText))
        return
    end
    local window = getNormalWindowOrNil()
    if not window then return end

    local visibleRect, clientRect, area = window.visibleRect, window.clientRect, window.workArea
    local aspectRatio = clientRect.right / clientRect.bottom
    if mp.get_property_bool("keepaspect-window") then
        aspectRatio = getVideoAspectRatioOrNil() or aspectRatio
    end

    local borderWidth = visibleRect.right - visibleRect.left - clientRect.right
    local borderHeight = visibleRect.bottom - visibleRect.top - clientRect.bottom
    local maximumWidth = area.right - area.left - borderWidth
    local maximumHeight = area.bottom - area.top - borderHeight

    local largestWidth = math.min(maximumWidth, maximumHeight * aspectRatio)
    local smallestWidth = math.min(largestWidth, maximumHeight * 0.1 * aspectRatio)
    local width = clamp(clientRect.right * factor, smallestWidth, largestWidth)
    local height = width / aspectRatio

    moveAndResizeWindow(window, toPosition(window), round(width) + borderWidth, round(height) + borderHeight)
    trackPosition()
end

local function moveWindowToLastPosition()
    local window = getNormalWindowOrNil()
    if not window or not lastPosition then return end
    local rect = window.visibleRect
    moveAndResizeWindow(window, lastPosition, rect.right - rect.left, rect.bottom - rect.top)
end

local function pausePositionTracking()
    trackPosition()
    isPositionTrackingPaused = true
end

local function moveWindowToLastPositionAndResumeTracking()
    moveWindowToLastPosition()
    isPositionTrackingPaused = false
end

local function readPositionOrNil()
    local file = io.open(POSITION_FILE, "r")
    if not file then return nil end
    local position = utils.parse_json(file:read("*a"))
    file:close()
    if type(position) ~= "table" then return nil end
    for _, field in ipairs({ "horizontalAnchor", "verticalAnchor", "x", "y", "width", "height" }) do
        if type(position[field]) ~= "number" then return nil end
    end
    return position
end

local function savePosition()
    trackPosition()
    if not lastPosition then return end
    -- The user did not resize the window, so we keep the saved width. Otherwise one portrait video would make the window smaller for all videos after it.
    if savedWidth and lastPosition.width == openedWidth then lastPosition.width = savedWidth end
    local file, errorMessage = io.open(POSITION_FILE, "w")
    if not file then
        mp.msg.error("Cannot save the window position: " .. errorMessage)
        return
    end
    file:write(utils.format_json(lastPosition))
    file:close()
end

-- mpv uses the x and y of geometry only when it creates the window. Without this, the window appears in the center of the screen and then jumps.
local function setInitialGeometry()
    local rect, area = toVisibleRectInsideWorkArea(lastPosition, lastPosition.width, lastPosition.height)
    local x = lastPosition.horizontalAnchor == ANCHOR_END and "-" .. (area.right - rect.right) or "+" .. (rect.left - area.left)
    local y = lastPosition.verticalAnchor == ANCHOR_END and "-" .. (area.bottom - rect.bottom) or "+" .. (rect.top - area.top)
    mp.set_property("geometry", x .. y)
end

-- We use autofit and not the W of geometry, because autofit-larger can then limit the height for portrait videos.
local function setInitialWidth()
    if mp.get_property("autofit", "") ~= "" then return end
    mp.set_property("autofit", tostring(round(lastPosition.width)))
    if mp.get_property("autofit-larger", "") == "" then mp.set_property("autofit-larger", "100%x100%") end
end

local waitForWindowTimer = nil

-- window-id is available before mpv shows the window, and mpv sets the window position when it shows the window.
local function restorePositionWhenWindowIsVisible(_, windowId)
    if waitForWindowTimer then waitForWindowTimer:kill() end
    if not windowId then return end
    waitForWindowTimer = mp.add_periodic_timer(0.01, function()
        if user32.IsWindowVisible(ffi.cast("void*", windowId)) == 0 then return end
        waitForWindowTimer:kill()
        moveWindowToLastPosition()
        local window = getNormalWindowOrNil()
        if window then openedWidth = window.visibleRect.right - window.visibleRect.left end
    end)
end

mp.register_script_message("scale-window", scaleWindow)

-- A geometry from mpv.conf or the command line has priority over the saved position.
if mp.get_property("geometry", "") == "" then
    lastPosition = readPositionOrNil()
    if lastPosition then
        savedWidth = lastPosition.width
        setInitialGeometry()
        setInitialWidth()
    end
end

mp.observe_property("window-id", "number", restorePositionWhenWindowIsVisible)
mp.register_event("start-file", pausePositionTracking)
mp.register_event("end-file", pausePositionTracking)
mp.register_event("playback-restart", function()
    if isPositionTrackingPaused then moveWindowToLastPositionAndResumeTracking() end
end)
mp.observe_property("idle-active", "bool", function(_, isIdle)
    if isIdle then moveWindowToLastPositionAndResumeTracking() end
end)
-- mpv has no event for a moved window.
mp.add_periodic_timer(0.5, trackPosition)
mp.register_event("shutdown", savePosition)
