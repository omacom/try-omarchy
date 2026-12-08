-- Try Omarchy's Hyprland additions for the Mac VM. Loaded from the user's
-- Omarchy toggles directory (~/.local/state/omarchy/toggles/hypr), which
-- Omarchy reads after the user's own configuration on every reload, so no
-- Omarchy or user file is edited. The try-omarchy package owns this file.

local function host_option(expected)
  local file = io.open("/run/try-omarchy/cmdline", "r")
  if not file then
    return false
  end
  local options = file:read("*a") or ""
  file:close()
  for option in options:gmatch("%S+") do
    if option == expected then
      return true
    end
  end
  return false
end

if host_option("omarchy.qemu_virgl=1") then
  -- QEMU's Cocoa display draws the Mac cursor outside the guest scanout for
  -- immediate motion, so the guest cursor stays hidden. The window's backing
  -- size and refresh rate arrive through Virtio GPU EDID; the sync helper
  -- applies them at start and again after every configuration reload.
  hl.config({ cursor = { invisible = true } })
  o.exec_on_start("/usr/bin/omarchy-native-display-sync")
  hl.on("config.reloaded", function()
    -- Omarchy hides the pointer while a session starts and then restores the
    -- cursor settings it captured (default/hypr/startup-cursor.lua), which
    -- can predate this file. Keep the guest cursor hidden in that capture,
    -- and once more after its 15-second reveal fallback.
    if type(omarchy_startup_cursor) == "table" and type(omarchy_startup_cursor.config) == "table" then
      omarchy_startup_cursor.config.invisible = true
    end
    hl.timer(function()
      hl.config({ cursor = { invisible = true } })
    end, { timeout = 16000, type = "oneshot" })
    hl.exec_cmd("/usr/bin/omarchy-native-display-sync --once")
  end)
  -- The Mac places its pointer on each output from the guest's own layout.
  -- A move fires monitor.layout_changed and a new scale config.props_refreshed;
  -- the reporter sends only a layout that changed. A scale can take effect
  -- after the event that announced it, with no event after it, so the layout
  -- is read again a second after the last event of a burst.
  local layout_events = 0
  local function report_display_layout()
    hl.exec_cmd("/usr/lib/try-omarchy/display-report")
    layout_events = layout_events + 1
    local event = layout_events
    hl.timer(function()
      if event == layout_events then
        hl.exec_cmd("/usr/lib/try-omarchy/display-report")
      end
    end, { timeout = 1000, type = "oneshot" })
  end
  for _, event in ipairs({ "hyprland.start", "monitor.added", "monitor.removed",
                           "monitor.layout_changed", "config.props_refreshed" }) do
    hl.on(event, report_display_layout)
  end
  -- Omarchy's screensaver shows the cursor again as it exits, right before
  -- its window closes. Hide it whenever a window goes away; it is already
  -- hidden, so for any other window this changes nothing. When the window is
  -- closed first, the screensaver's own reveal comes after this, so hide it
  -- once more a moment later.
  hl.on("window.destroy", function()
    hl.config({ cursor = { invisible = true } })
    hl.timer(function()
      hl.config({ cursor = { invisible = true } })
    end, { timeout = 1000, type = "oneshot" })
  end)
  -- omarchy-system-lock can reveal the cursor after the window timer (#496).
  hl.on("config.props_refreshed", function()
    if hl.get_config("cursor.invisible") == false then
      hl.config({ cursor = { invisible = true } })
    end
  end)
end

pcall(dofile, "/usr/share/try-omarchy/pinch-input.lua")
pcall(dofile, "/usr/share/try-omarchy/apple-keyboard-input.lua")
