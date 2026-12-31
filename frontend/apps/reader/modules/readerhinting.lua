local EventListener = require("ui/widget/eventlistener")

local DHINTCOUNT = (G_defaults and G_defaults:readSetting("DHINTCOUNT")) or 1

local function getCanvasContext()
    local loaded = package.loaded["document/canvascontext"]
    if loaded then
        return loaded
    end
    local ok, mod = pcall(require, "document/canvascontext")
    if ok and type(mod) == "table" then
        return mod
    end
    return nil
end

local ReaderHinting = EventListener:extend{
    hinting_states = nil, -- array
}

function ReaderHinting:init()
    self.hinting_states = {}
end

function ReaderHinting:onHintPage()
    if not self.view.hinting then return true end
    local state = self.view.state
    local curr_page = state and state.page
    if not curr_page then return true end

    local num_pages = self.document and self.document.info and self.document.info.number_of_pages or 0
    if num_pages <= 0 then return true end

    local hint_count = DHINTCOUNT or 1
    local rot = state.rotation
    local gamma = state.gamma
    local sat = state.saturation

    -- Bidirectional prefetch priority: forward (page+1..page+DHINTCOUNT), then backward (page-1)
    local targets = {}
    for i = 1, hint_count do
        if curr_page + i <= num_pages then
            table.insert(targets, curr_page + i)
        end
    end
    if curr_page - 1 >= 1 then
        table.insert(targets, curr_page - 1)
    end

    local pending = {}
    local can_check_cache = type(self.document.isPageCached) == "function"
    for _, pageno in ipairs(targets) do
        -- Always pass no_side_effects = true so prefetching never mutates view.use_bbox
        local zoom = self.zoom:getZoom(pageno, true)
        if not (can_check_cache and self.document:isPageCached(pageno, zoom, rot, gamma, sat)) then
            table.insert(pending, { page = pageno, zoom = zoom })
        end
    end

    if #pending == 0 then
        return true
    end

    -- Dual-core hint burst: keep both CPU cores awake once across all uncached prefetch pages
    -- instead of hotplug-bouncing per page, and always restore to 1 core on exit.
    local CanvasContext = getCanvasContext()
    local burst_managed = false
    if CanvasContext and CanvasContext.device and CanvasContext.enableCPUCores then
        CanvasContext:enableCPUCores(2)
        self.document._hint_burst_active = true
        burst_managed = true
    end

    local ok, err = pcall(function()
        for _, item in ipairs(pending) do
            self.document:hintPage(item.page, item.zoom, rot, gamma, sat)
        end
    end)

    if burst_managed then
        self.document._hint_burst_active = nil
        CanvasContext:enableCPUCores(1)
    end

    if not ok then
        error(err)
    end
    return true
end

function ReaderHinting:onSetHinting(hinting)
    self.view.hinting = hinting
end

function ReaderHinting:onDisableHinting()
    table.insert(self.hinting_states, self.view.hinting)
    self.view.hinting = false
    return true
end

function ReaderHinting:onRestoreHinting()
    self.view.hinting = table.remove(self.hinting_states)
    return true
end

return ReaderHinting
