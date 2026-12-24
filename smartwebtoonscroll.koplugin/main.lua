-- Smart Webtoon Scroll 0.3.2 - Single panel side crop
-- Based on the integration/rendering ideas of Webtoon Helper 2.2.4.
-- Instead of detecting panels, every CBZ/CBR page is treated as part of one
-- continuous vertical strip. A page turn moves roughly one screen, then looks
-- around the target for a white/black separator and snaps just AFTER it.

local Blitbuffer = require("ffi/blitbuffer")
local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local Event = require("ui/event")
local Font = require("ui/font")
local LuaSettings = require("luasettings")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local Geom = require("ui/geometry")
local ScrollableContainer = require("ui/widget/container/scrollablecontainer")
local Screen = require("device").screen
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("gettext")

local StripOverlay = WidgetContainer:extend{ plugin = nil }
function StripOverlay:paintTo(bb, x, y)
    local P = self.plugin
    if not P or not P.is_enabled or not P.current_y then return end
    P:paintViewport(bb)
end

local SmartScroll = WidgetContainer:extend{
    name = "smart_webtoon_scroll",
    is_doc_only = true,
    is_enabled = true,

    -- Separator detection. Deliberately simple: no panel recognition.
    white_threshold = 245,
    white_ratio = 0.985,
    black_threshold = 14,
    black_ratio = 0.990,
    min_gap_px = 22,          -- native/source px minimum (before analysis scale)
    adaptive_gap_ratio = 0.006,
    analysis_max_width = 360,
    -- A row is blank only if at most this share of its pixels differs from the
    -- background. Thin balloon tips and hair must count as artwork.
    max_outlier_ratio = 0.002,
    top_padding_px = 3,        -- blank space kept above the first artwork

    -- Navigation.
    search_range = 0.40,      -- +/- 40% of screen around nominal next boundary
    overlap_ratio = 0.035,    -- fallback overlap when a panel must be split
    min_advance_ratio = 0.58, -- never snap absurdly close to current top
    max_advance_ratio = 1.30,

    page_cache = {},
    render_cache = {},
    render_cache_order = {},
    preload_pending = false,
    preload_pages = 2,
    layout = nil,
    current_y = nil,
    overlay = nil,
    navigating = false,
    history = {},              -- screens left with Next, restored by Previous
    arrival = "start",         -- how the current screen was reached (debug)
    debug_overlay = false,
    crop_sides = true,         -- enlarge a lone panel by removing empty sides
    crop_max_zoom = 0.18,
    crop_min_zoom = 0.03,      -- below this the change is not worth it

    -- Webtoon Helper-style fit-to-height, deliberately limited:
    -- if the next separator is only a little below the screen, shrink the
    -- current slice just enough to show it completely.
    fit_to_height = true,
    fit_min_scale = 0.88, -- user setting: 12% maximum reduction
    fit_end = nil,
    fit_scale = 1.0,
    fit_at_page_end = false,
    fit_resume_y = nil,

    -- Optional right sidebar: narrows the webtoon render area on wide displays.
    sidebar_enabled = false,
    sidebar_ratio = 0.10,
}

function SmartScroll:readSettings()
    self.settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/smart_webtoon_scroll.lua")
    local function n(k,d) return tonumber(self.settings:readSetting(k)) or d end
    self.is_enabled = self.settings:readSetting("is_enabled") ~= false
    self.white_threshold = n("white_threshold",245)
    self.white_ratio = n("white_ratio",0.985)
    self.black_threshold = n("black_threshold",14)
    self.black_ratio = n("black_ratio",0.990)
    self.min_gap_px = n("min_gap_px",22)
    self.adaptive_gap_ratio = n("adaptive_gap_ratio",0.006)
    self.search_range = n("search_range",0.40)
    self.overlap_ratio = n("overlap_ratio",0.035)
    self.fit_to_height = self.settings:readSetting("fit_to_height") ~= false
    self.fit_min_scale = n("fit_min_scale",0.88)
    self.preload_pages = math.max(0, math.min(10, math.floor(n("preload_pages",2))))
    self.sidebar_enabled = self.settings:readSetting("sidebar_enabled") == true
    self.top_padding_px = math.max(0, math.min(40, n("top_padding_px",3)))
    self.crop_sides = self.settings:readSetting("crop_sides") ~= false
    self.debug_overlay = self.settings:readSetting("debug_overlay") == true
    self.sidebar_ratio = math.max(0.01, math.min(0.20, n("sidebar_ratio",0.10)))
end

function SmartScroll:saveSettings()
    for _,k in ipairs{
        "is_enabled","white_threshold","white_ratio","black_threshold","black_ratio",
        "min_gap_px","adaptive_gap_ratio","search_range","overlap_ratio","fit_to_height","fit_min_scale","preload_pages",
        "sidebar_enabled","sidebar_ratio","debug_overlay","top_padding_px","crop_sides"
    } do self.settings:saveSetting(k,self[k]) end
    self.settings:flush()
end

function SmartScroll:init()
    self:readSettings()
    Dispatcher:registerAction("smart_webtoon_next", {category="none", event="SmartWebtoonNext", title=_("Smart Webtoon: next screen"), paging=true})
    Dispatcher:registerAction("smart_webtoon_prev", {category="none", event="SmartWebtoonPrev", title=_("Smart Webtoon: previous screen"), paging=true})
    Dispatcher:registerAction("smart_webtoon_toggle", {category="none", event="SmartWebtoonToggle", title=_("Smart Webtoon: toggle"), paging=true})
end

function SmartScroll:pageCount()
    return (self.ui.document.info and self.ui.document.info.number_of_pages) or 1
end

-- Build the virtual strip in DISPLAY pixels. Every physical image is fit to
-- screen width independently, so pages with different source widths still join.
function SmartScroll:buildLayout()
    local full_sw = Screen:getWidth()
    local sw = self.sidebar_enabled and math.max(1, math.floor(full_sw * (1-self.sidebar_ratio) + 0.5)) or full_sw
    local pages, y = {}, 0
    for p=1,self:pageCount() do
        local d = self.ui.document:getNativePageDimensions(p)
        if d and d.w and d.h and d.w > 0 and d.h > 0 then
            local scale = sw / d.w
            local dh = math.max(1, math.floor(d.h * scale + 0.5))
            pages[#pages+1] = {page=p, native_w=d.w, native_h=d.h, scale=scale, y0=y, y1=y+dh, display_h=dh}
            y = y + dh
        end
    end
    self.layout = {pages=pages, total_h=y, screen_w=sw, full_screen_w=full_sw}
end

function SmartScroll:getPageLayout(page)
    if not self.layout then self:buildLayout() end
    for _,p in ipairs(self.layout.pages) do if p.page == page then return p end end
end

-- Analyze only horizontal blank bands. This is NOT panel detection.
function SmartScroll:analyzePage(page)
    if self.page_cache[page] then return self.page_cache[page] end
    local doc = self.ui.document
    local native = doc:getNativePageDimensions(page)
    if not native or native.w < 1 or native.h < 1 then return nil end
    local zoom = math.min(1, self.analysis_max_width / native.w)
    local ok,tile = pcall(function() return doc:renderPage(page,nil,zoom,0,1.0,1.0,true) end)
    if not ok or not tile or not tile.bb then return nil end
    local bb,aw,ah = tile.bb,tile.bb.w,tile.bb.h
    -- Check every column: skipping columns can miss a narrow tip entirely.
    -- The scan of a row stops as soon as it is clearly artwork.
    local max_outliers = math.floor(aw*self.max_outlier_ratio)
    local white_min, black_max = self.white_threshold, self.black_threshold
    local blank, rows = {}, {}
    for yy=0,ah-1 do
        local not_white, not_black = 0,0
        for xx=0,aw-1 do
            local px = bb:getPixel(xx,yy):getColor8().a
            if px < white_min then not_white=not_white+1 end
            if px > black_max then not_black=not_black+1 end
            if not_white > max_outliers and not_black > max_outliers then break end
        end
        local white = not_white <= max_outliers
        blank[yy+1] = white or not_black <= max_outliers
        local r = {white=white}
        if not blank[yy+1] then
            -- first/last column that differs from a white or a black background
            local function edge(from,to,step,differs)
                for xx=from,to,step do
                    if differs(bb:getPixel(xx,yy):getColor8().a) then return xx end
                end
            end
            local function nw(px) return px < white_min end
            local function nb(px) return px > black_max end
            r.wl, r.wr = edge(0,aw-1,1,nw), edge(aw-1,0,-1,nw)
            r.bl, r.br = edge(0,aw-1,1,nb), edge(aw-1,0,-1,nb)
        end
        rows[yy+1] = r
    end
    local native_gap = math.max(self.min_gap_px, math.floor(native.h*self.adaptive_gap_ratio+0.5))
    local min_gap = math.max(2, math.floor(native_gap*zoom+0.5))
    local gaps, yy = {}, 1
    while yy <= ah do
        if blank[yy] then
            local s = yy
            while yy <= ah and blank[yy] do yy=yy+1 end
            local e = yy-1
            if e-s+1 >= min_gap then
                -- source/native coordinates, end-exclusive-ish
                local n0 = math.max(0, math.floor((s-1)/zoom))
                local n1 = math.min(native.h, math.ceil(e/zoom))
                gaps[#gaps+1] = {y0=n0, y1=n1, h=n1-n0}
            end
        else yy=yy+1 end
    end
    local out = {native=native, gaps=gaps, zoom=zoom, blank=blank, rows=rows}
    self.page_cache[page] = out
    return out
end

-- Return all useful separator positions as GLOBAL DISPLAY Y coordinates.
-- We snap to the END of a blank band so the next screen starts with content,
-- not with a useless white/black separator at its top.
function SmartScroll:globalSeparatorsInRange(a,b)
    local out = {}
    if not self.layout then self:buildLayout() end
    for _,pl in ipairs(self.layout.pages) do
        if pl.y1 >= a and pl.y0 <= b then
            local an = self:analyzePage(pl.page)
            if an then
                for _,g in ipairs(an.gaps) do
                    local gs = pl.y0 + g.y0*pl.scale
                    local ge = pl.y0 + g.y1*pl.scale
                    if ge >= a and ge <= b then
                        out[#out+1] = {pos=ge, start=gs, finish=ge, gap_h=ge-gs, page=pl.page}
                    end
                end
            end
        end
    end
    return out
end

-- Is the strip row at global display position y blank?
function SmartScroll:isBlankAt(y)
    for _,pl in ipairs(self.layout.pages) do
        if y >= pl.y0 and y < pl.y1 then
            local an=self:analyzePage(pl.page)
            if not an then return false end
            local row=math.floor((y-pl.y0)/pl.scale*an.zoom)+1
            return an.blank[math.max(1,math.min(#an.blank,row))] == true, pl, an
        end
    end
    return false
end

-- Move up into the blank space above y, at most top_padding_px, so the first
-- artwork never touches (or crosses) the top edge of the screen.
function SmartScroll:padTop(y)
    local limit=math.max(0,y-Screen:scaleBySize(self.top_padding_px))
    while y-1 >= limit and self:isBlankAt(y-1) do y=y-1 end
    return y
end

-- If a destination lands inside a separator, advance through that contiguous
-- blank area (also across images) until artwork starts, then keep the padding.
function SmartScroll:skipBlankAt(pos)
    if not self.layout then self:buildLayout() end
    local y=math.max(0,pos)
    while y < self.layout.total_h do
        local blank,pl,an=self:isBlankAt(y)
        if not blank then break end
        local step=math.max(1,math.floor((1/an.zoom)*pl.scale+0.5))
        y=math.min(pl.y1,y+step)
    end
    -- Rows are coarser than screen pixels: back up past any overshoot first.
    while y-1 >= pos and not self:isBlankAt(y-1) and y > pos do y=y-1 end
    return self:padTop(y)
end

function SmartScroll:findBestSnap(target, direction)
    local sh = Screen:getHeight()
    local radius = sh * self.search_range
    local cur = self.current_y or 0
    local minpos, maxpos
    if direction > 0 then
        minpos = math.max(cur + sh*self.min_advance_ratio, target-radius)
        maxpos = math.min(cur + sh*self.max_advance_ratio, target+radius)
    else
        -- For backwards navigation target is an estimated previous top.
        minpos = math.max(0, target-radius)
        maxpos = math.min(cur - sh*0.40, target+radius)
    end
    if maxpos <= minpos then return nil end
    local gaps = self:globalSeparatorsInRange(minpos,maxpos)
    local best,bestscore
    for _,g in ipairs(gaps) do
        local dist = math.abs(g.pos-target) / math.max(1,radius)
        local bonus = math.min(0.30, g.gap_h / math.max(1,sh) * 2.0)
        local score = dist - bonus
        if not bestscore or score < bestscore then best,bestscore=g,score end
    end
    return best
end

-- Webtoon Helper-style *single* feature: fit the current slice to height.
-- We do not restore panel segmentation. We simply look for the first strict
-- separator a little below the normal screen bottom. If it can be reached with
-- only a modest reduction, that whole slice is rendered on the current screen.
function SmartScroll:updateFitToHeight()
    self.fit_end=nil; self.fit_scale=1.0; self.fit_at_page_end=false; self.fit_resume_y=nil
    if not self.fit_to_height or not self.current_y or not self.layout then return end

    local sh=Screen:getHeight()

    -- D7: one-shot suppression used only when leaving a fitted slice.
    -- The current fitted screen keeps its fit.  On the following Next, the
    -- destination is committed at the end of the cached separator and this
    -- single fit recalculation is suppressed, preventing the destination from
    -- immediately growing a new fit across that separator.  The flag is
    -- consumed here, so all later navigation uses the normal fit logic again.
    if self.suppress_next_fit_update then
        self.suppress_next_fit_update=nil
        self.fit_boundary_lock=self.suppress_fit_gap
        self.suppress_fit_gap=nil
        return
    end
    self.fit_boundary_lock=nil

    local normal_bottom=self.current_y+sh
    local furthest=self.current_y + sh/self.fit_min_scale

    -- Important: do not fit when the normal bottom already lands inside a
    -- separator. In that case the normal 0.2 snap/trim logic is already ideal.
    local around=self:globalSeparatorsInRange(normal_bottom-sh*0.015, normal_bottom+sh*0.015)
    for _,g in ipairs(around) do
        if normal_bottom >= g.start and normal_bottom <= g.finish then return end
    end

    -- Find the FIRST safe content boundary only a little below the viewport.
    -- A boundary may be either:
    --   1) the START of a detected white/black separator, or
    --   2) the END of a physical CBZ/CBR image.
    -- The second case is important for webtoons whose individual image file is
    -- just a little taller than the screen and has no detectable separator at
    -- its bottom: it can now be reduced to fit completely instead of split.
    local scan_end=math.min(self.layout.total_h, furthest + sh)
    local content_end=nil
    local content_end_is_page=false
    local content_resume=nil

    local gaps=self:globalSeparatorsInRange(normal_bottom+1, scan_end)
    for _,g in ipairs(gaps) do
        local candidate=g.start
        if candidate > normal_bottom and candidate <= furthest
           and (not content_end or candidate < content_end) then
            content_end=candidate
            content_end_is_page=false
            content_resume=g.finish
        end
    end

    -- D8: a physical CBZ image boundary is NOT automatically a panel end.
    -- If the next image starts with artwork, the panel is continuous across
    -- files and only a real cached white/black separator may end the fit.
    -- Keep the old page-end fit only for the final image, or when the first
    -- analysed row of the following image is itself blank.
    for i,pl in ipairs(self.layout.pages) do
        local candidate=pl.y1
        if candidate > normal_bottom and candidate <= furthest
           and (not content_end or candidate < content_end) then
            local safe_page_end = (i == #self.layout.pages)
            if not safe_page_end then
                local nextpl=self.layout.pages[i+1]
                local an=nextpl and self:analyzePage(nextpl.page) or nil
                if an and an.blank then
                    safe_page_end=(an.blank[1] == true)
                end
            end
            if safe_page_end then
                content_end=candidate
                content_end_is_page=true
                content_resume=candidate
            end
        end
    end

    if not content_end then return end
    local span=content_end-self.current_y
    local scale=math.min(1.0, sh/math.max(1,span))
    if scale >= self.fit_min_scale and scale < 0.999 then
        -- Render only through the end of the current content. On Next, resume
        -- after the triggering separator (or at the physical image boundary).
        self.fit_end=content_end
        self.fit_scale=scale
        self.fit_at_page_end=content_end_is_page
        self.fit_resume_y=content_resume or content_end
    end
end

function SmartScroll:syncUnderlyingPage()
    if not self.layout then return end
    local y = self.current_y or 0
    local page = 1
    for _,pl in ipairs(self.layout.pages) do
        if y >= pl.y0 and y < pl.y1 then page=pl.page; break end
        if y >= pl.y1 then page=pl.page end
    end
    if self.ui.paging and self.ui.paging.current_page ~= page then
        self.navigating=true
        self.ui.paging:onGotoPage(page)
        self.navigating=false
    end
end

function SmartScroll:setY(y)
    if not self.layout then self:buildLayout() end
    local maxy = math.max(0,self.layout.total_h-Screen:getHeight())
    self.current_y = math.max(0,math.min(maxy,math.floor(y+0.5)))
    self:syncUnderlyingPage()
    self:updateFitToHeight()
    UIManager:setDirty(self.ui.view.dialog,"full")
    self:schedulePreload()
end

function SmartScroll:nextScreen()
    if not self.current_y then self.current_y=0 end
    local sh=Screen:getHeight()
    local maxy=math.max(0,self.layout.total_h-sh)

    -- At the real end of the virtual strip, emit KOReader's EndOfBook
    -- event directly. ReaderPaging normally emits this only after a native
    -- page turn fails to move; doing it here avoids consuming an extra tap.
    if self.current_y >= maxy-1 and not (self.fit_end and self.fit_end > self.current_y) then
        if self.ui then
            self.ui:handleEvent(Event:new("EndOfBook"))
            return true
        end
        return false
    end

    local plan=self:planNext()
    if plan.fit_resume then
        self.suppress_next_fit_update=true
        self.suppress_fit_gap=plan.fit_gap
    end

    local old=self:snapshot()
    self.arrival=plan.kind
    self:setY(plan.y)
    if self.current_y ~= old.y then
        self.history[#self.history+1]=old
        if #self.history > 200 then table.remove(self.history,1) end
    end
    return true
end

-- Where would Next go from here? Changes nothing.
function SmartScroll:planNext()
    local sh=Screen:getHeight()
    if self.fit_end and self.fit_end > self.current_y then
        -- Preserve the fit that rendered the current screen. Resume after the
        -- separator that ended it, then suppress exactly one destination fit
        -- recalculation so the following panel starts cleanly at the top.
        local ny=self:skipBlankAt(self.fit_resume_y or self.fit_end)

        local near=self:globalSeparatorsInRange(self.fit_end-sh*0.03,ny+sh*0.03)
        local best=nil
        for _,g in ipairs(near) do
            if g.start <= self.fit_end+Screen:scaleBySize(4)
               and g.finish >= self.fit_end-Screen:scaleBySize(4) then
                best=g; break
            end
            if g.finish <= ny+Screen:scaleBySize(4) then
                if not best or math.abs(g.finish-ny) < math.abs(best.finish-ny) then best=g end
            end
        end
        return {y=ny, kind="after fit", fit_resume=true, fit_gap=best}
    end
    local snap=self:findBestSnap(self.current_y+sh,1)
    local ny=snap and snap.pos or (self.current_y + sh*(1-self.overlap_ratio))
    return {y=self:skipBlankAt(ny), kind=snap and "separator" or "forced cut", snap=snap}
end

function SmartScroll:snapshot()
    return {y=self.current_y, fit_end=self.fit_end, fit_scale=self.fit_scale,
        fit_at_page_end=self.fit_at_page_end, fit_resume_y=self.fit_resume_y,
        fit_boundary_lock=self.fit_boundary_lock, arrival=self.arrival}
end

-- Put a previous screen back exactly as it was, fit included.
function SmartScroll:restore(st)
    self.current_y=st.y
    self.fit_end, self.fit_scale = st.fit_end, st.fit_scale
    self.fit_at_page_end, self.fit_resume_y = st.fit_at_page_end, st.fit_resume_y
    self.fit_boundary_lock, self.arrival = st.fit_boundary_lock, st.arrival
    self.suppress_next_fit_update, self.suppress_fit_gap = nil, nil
    self:syncUnderlyingPage()
    UIManager:setDirty(self.ui.view.dialog,"full")
    self:schedulePreload()
end

function SmartScroll:openPreviousAtEnd()
    if not self.ui or not self.ui.document then return false end
    local FileChooser = require("ui/widget/filechooser")
    local fc = FileChooser:new{ ui = self.ui }
    local file = fc:getNextOrPreviousFileInFolder(self.ui.document.file, true)
    if not file then
        UIManager:show(InfoMessage:new{ text=_("This is the first file in the folder. No previous file to open.") })
        return true
    end

    -- Remember the exact destination. The new Reader instance consumes this
    -- one-shot marker and positions Smart Webtoon Scroll at its real EOF.
    G_reader_settings:saveSetting("smart_webtoon_open_at_end", file)
    G_reader_settings:flush()
    local filemanagerutil = require("apps/filemanager/filemanagerutil")
    UIManager:nextTick(function()
        filemanagerutil.openFile(self.ui, file)
    end)
    return true
end

function SmartScroll:prevScreen()
    local st=table.remove(self.history)
    if st then self:restore(st); return true end
    if not self.current_y or self.current_y <= 0 then
        self:setY(0)
        return self:openPreviousAtEnd()
    end
    local sh=Screen:getHeight()
    local target=self.current_y-sh
    local snap=self:findBestSnap(target,-1)
    local ny=snap and self:padTop(snap.pos) or (self.current_y-sh*(1-self.overlap_ratio))
    self.arrival=snap and "back: separator" or "back: forced cut"
    self:setY(ny); return true
end

function SmartScroll:onSmartWebtoonNext() return self:nextScreen() end
function SmartScroll:onSmartWebtoonPrev() return self:prevScreen() end
function SmartScroll:onSmartWebtoonToggle()
    self.is_enabled=not self.is_enabled; self:saveSettings()
    if self.is_enabled then self:resetAtPage(self.ui.paging.current_page or 1) else UIManager:setDirty(self.ui.view.dialog,"full") end
    return true
end

function SmartScroll:renderCacheKey(page, scale)
    return tostring(page) .. "@" .. string.format("%.5f", scale)
end

function SmartScroll:getRenderedPage(page, scale)
    local key=self:renderCacheKey(page,scale)
    local cached=self.render_cache[key]
    if cached and cached.bb then return cached end
    local ok,tile=pcall(function()
        return self.ui.document:renderPage(page,nil,scale,0,1.0,1.0,true)
    end)
    if not ok or not tile or not tile.bb then return nil end
    self.render_cache[key]=tile
    self.render_cache_order[#self.render_cache_order+1]=key
    local max_cache=math.max(2,self.preload_pages+1)
    while #self.render_cache_order > max_cache do
        local old=table.remove(self.render_cache_order,1)
        if old ~= key then self.render_cache[old]=nil end
    end
    return tile
end

function SmartScroll:fitSideColor(srcbb, sy, hh)
    if not srcbb or srcbb.w < 2 or srcbb.h < 1 then return Blitbuffer.COLOR_WHITE end
    local y0=math.max(0,sy)
    local y1=math.min(srcbb.h-1,sy+hh-1)
    if y1 < y0 then return Blitbuffer.COLOR_WHITE end
    local step=math.max(1,math.floor((y1-y0+1)/24))
    local inset=math.min(2,math.max(0,math.floor(srcbb.w/100)))
    local xs={inset, math.max(0,srcbb.w-1-inset)}
    local sum,n=0,0
    for yy=y0,y1,step do
        for _,xx in ipairs(xs) do
            local ok,px=pcall(function() return srcbb:getPixel(xx,yy):getColor8().a end)
            if ok and px then sum=sum+px; n=n+1 end
        end
    end
    if n>0 and (sum/n) < 128 then return Blitbuffer.COLOR_BLACK end
    return Blitbuffer.COLOR_WHITE
end

function SmartScroll:schedulePreload()
    if self.preload_pages <= 0 or self.preload_pending or not self.layout or not self.current_y then return end
    self.preload_pending=true
    UIManager:scheduleIn(0.08,function()
        self.preload_pending=false
        if not self.is_enabled or not self.layout or not self.current_y then return end
        local sh=Screen:getHeight()
        local probe=(self.fit_resume_y or self.fit_end or (self.current_y+sh)) + Screen:scaleBySize(2)
        local first=nil
        for i,pl in ipairs(self.layout.pages) do
            if pl.y1 > probe then first=i; break end
        end
        if not first then return end
        local last=math.min(#self.layout.pages,first+self.preload_pages-1)
        for i=first,last do
            local pl=self.layout.pages[i]
            self:getRenderedPage(pl.page,pl.scale)
        end
    end)
end

function SmartScroll:viewportBackgroundColor(top, bottom, f)
    -- Pick one adaptive background for the WHOLE visible viewport.
    -- Sample the left/right edges of every visible rendered slice and weight
    -- naturally by the number of sampled rows. This reuses the render cache.
    local sum,n=0,0
    for _,pl in ipairs(self.layout.pages) do
        if pl.y1 > top and pl.y0 < bottom then
            local vis0=math.max(top,pl.y0)
            local vis1=math.min(bottom,pl.y1)
            local tile=self:getRenderedPage(pl.page,pl.scale*f)
            if tile and tile.bb and tile.bb.w >= 2 and tile.bb.h >= 1 then
                local sy=math.max(0,math.floor((vis0-pl.y0)*f+0.5))
                local hh=math.max(1,math.floor((vis1-vis0)*f+0.5))
                local y0=math.max(0,sy)
                local y1=math.min(tile.bb.h-1,sy+hh-1)
                if y1 >= y0 then
                    local step=math.max(1,math.floor((y1-y0+1)/24))
                    local inset=math.min(2,math.max(0,math.floor(tile.bb.w/100)))
                    local xs={inset,math.max(0,tile.bb.w-1-inset)}
                    for yy=y0,y1,step do
                        for _,xx in ipairs(xs) do
                            local ok,px=pcall(function() return tile.bb:getPixel(xx,yy):getColor8().a end)
                            if ok and px then sum=sum+px; n=n+1 end
                        end
                    end
                end
            end
        end
    end
    if n>0 and (sum/n) < 128 then return Blitbuffer.COLOR_BLACK end
    return Blitbuffer.COLOR_WHITE
end

-- Is the screen showing exactly one whole panel with empty space at its sides?
-- Returns {zoom, x0, x1, bottom, black} or nil plus the reason.
function SmartScroll:findCrop()
    if not self.crop_sides then return nil, "off" end
    if self.fit_end then return nil, "Fit in use" end
    local sh,sw=Screen:getHeight(),self.layout.screen_w
    local top=self.current_y
    local bottom=top+sh
    if top > 0 and not self:isBlankAt(top) and self:isBlankAt(top-1) == false then
        return nil, "panel starts above screen"
    end

    local blocks, block, black = {}, nil, nil
    local min_gap=self.min_gap_px
    for _,pl in ipairs(self.layout.pages) do
        if pl.y1 > top and pl.y0 <= bottom then
            local an=self:analyzePage(pl.page)
            if not an then return nil, "no analysis" end
            local k=pl.scale/an.zoom
            local first=math.floor(math.max(0,top-pl.y0)/k)+1
            local last=math.min(#an.rows, math.floor((bottom-pl.y0)/k)+1)
            for i=first,last do
                local r=an.rows[i]
                local y0,y1=pl.y0+(i-1)*k, math.min(pl.y1,pl.y0+i*k)
                if an.blank[i] then
                    if block then black = not r.white end
                else
                    if not block or y0-block.y1 > min_gap*pl.scale then
                        block={y0=y0,y1=y1}; blocks[#blocks+1]=block
                    end
                    block.y1=y1
                    for _,c in ipairs{"w","b"} do
                        local l,rr=r[c.."l"],r[c.."r"]
                        if l then
                            block[c.."l"]=math.min(block[c.."l"] or l*k, l*k)
                            block[c.."r"]=math.max(block[c.."r"] or 0, (rr+1)*k)
                        end
                    end
                end
            end
        end
    end
    if #blocks ~= 1 then return nil, #blocks.." panels on screen" end
    block=blocks[1]
    if block.y1 >= bottom or black == nil then return nil, "panel continues below" end
    local c=black and "b" or "w"
    if not block[c.."l"] then return nil, "nothing to crop" end
    local pad=Screen:scaleBySize(self.top_padding_px)
    local x0=math.max(0,block[c.."l"]-pad)
    local x1=math.min(sw,block[c.."r"]+pad)
    local height=math.min(bottom,block.y1+pad)-top
    local zoom=math.min(sw/(x1-x0), sh/height, 1+self.crop_max_zoom)
    if zoom < 1+self.crop_min_zoom then return nil, "no useful space" end
    return {zoom=zoom, x0=x0, x1=x1, bottom=top+height, black=black}
end

function SmartScroll:paintViewport(bb)
    if not self.layout then self:buildLayout() end
    local full_sw,sh=Screen:getWidth(),Screen:getHeight()
    local sw=(self.layout and self.layout.screen_w) or full_sw
    -- Sidebar ratio is TOTAL reserved width, split equally left/right.
    local content_x=math.floor((full_sw-sw)/2)

    local f=(self.fit_end and self.fit_scale) or 1.0
    local top=self.current_y
    local bottom=self.fit_end or (self.current_y+sh)
    local crop=self:findCrop()
    if crop then f=crop.zoom; bottom=crop.bottom end
    local viewport_color
    if crop then
        viewport_color=crop.black and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE
    else
        viewport_color=self:viewportBackgroundColor(top,bottom,f)
    end
    -- Paint first, then draw the webtoon over it: sidebar, Fit margins and any
    -- uncovered top/bottom area all inherit the same adaptive color.
    bb:paintRect(0,0,full_sw,sh,viewport_color)
    local dy=0

    for _,pl in ipairs(self.layout.pages) do
        if pl.y1 > top and pl.y0 < bottom then
            local vis0=math.max(top,pl.y0)
            local vis1=math.min(bottom,pl.y1)
            -- Render the physical CBZ image at its normal fit-to-width scale,
            -- multiplied by the tiny fit-to-height factor.
            local render_scale=pl.scale*f
            local tile=self:getRenderedPage(pl.page,render_scale)
            if tile and tile.bb then
                -- vis0/vis1 are in normal strip display coordinates; convert
                -- their page-relative positions to the reduced render.
                local sy=math.max(0,math.floor((vis0-pl.y0)*f+0.5))
                local hh=math.max(1,math.floor((vis1-vis0)*f+0.5))
                hh=math.min(hh,tile.bb.h-sy,sh-dy)
                local ww=math.min(sw,tile.bb.w)
                local srcx, inner_dx = 0, math.floor((sw-ww)/2)
                if crop then
                    -- Centre the kept columns; everything outside them is blank.
                    ww=math.min(sw,math.floor((crop.x1-crop.x0)*f+0.5),tile.bb.w)
                    srcx=math.max(0,math.min(tile.bb.w-ww,math.floor(crop.x0*f+0.5)))
                    inner_dx=math.floor((sw-ww)/2)
                end
                if hh>0 and ww>0 then
                    local dx=content_x+inner_dx
                    -- The full viewport has already been painted with the
                    -- adaptive edge color, so Fit/sidebar margins need no
                    -- separate fills here.
                    bb:blitFrom(tile.bb,dx,dy,srcx,sy,ww,hh)
                    dy=dy+hh
                end
            end
        end
        if dy>=sh then break end
    end
    if self.debug_overlay then self:paintDebug(bb) end
end

local function debugLabel(bb, text, x, y)
    local w=TextWidget:new{text=text, face=Font:getFace("cfont",14)}
    local size=w:getSize()
    bb:paintRect(x,y,size.w+8,size.h+4,Blitbuffer.COLOR_BLACK)
    bb:paintRect(x+1,y+1,size.w+6,size.h+2,Blitbuffer.COLOR_WHITE)
    w:paintTo(bb,x+4,y+2)
    w:free()
    return size.h+4
end

-- Dashed lines: separators found. Thick line: where Next will go.
function SmartScroll:paintDebug(bb)
    local sw,sh=Screen:getWidth(),Screen:getHeight()
    local top=self.current_y
    local crop,why=self:findCrop()
    local f=(crop and crop.zoom) or (self.fit_end and self.fit_scale) or 1.0
    local function toScreen(gy) return math.floor((gy-top)*f+0.5) end

    local gaps=self:globalSeparatorsInRange(top, top+sh/f)
    for i,g in ipairs(gaps) do
        local y=toScreen(g.pos)
        if y >= 0 and y < sh-2 then
            for x=0,sw-1,16 do
                bb:paintRect(x,y,8,2,Blitbuffer.COLOR_BLACK)
                bb:paintRect(x+8,y,8,2,Blitbuffer.COLOR_WHITE)
            end
            debugLabel(bb,"S"..i,2,math.min(sh-24,y+5))
        end
    end

    local maxy=math.max(0,self.layout.total_h-sh)
    local at_end=top >= maxy-1 and not (self.fit_end and self.fit_end > top)
    local next_text="NEXT: end of chapter"
    if not at_end then
        local plan=self:planNext()
        local ny=math.max(0,math.min(maxy,math.floor(plan.y+0.5)))
        local y=toScreen(ny)
        local where="on screen"
        if y >= sh then where="below screen" end
        local line=math.max(0,math.min(sh-6,y))
        bb:paintRect(0,line,sw,6,Blitbuffer.COLOR_WHITE)
        bb:paintRect(0,line+1,sw,4,Blitbuffer.COLOR_BLACK)
        local label=y >= sh and "JUMP IS BELOW SCREEN" or "JUMP HERE"
        debugLabel(bb,label.." ("..plan.kind..")",math.floor(sw*0.45),math.max(0,line-26))
        next_text=string.format("NEXT: %s, +%d px, %s",plan.kind,ny-top,where)
    end

    local fit_text="FIT: no"
    if self.fit_end then
        fit_text=string.format("FIT: YES, %.1f%% smaller",(1-self.fit_scale)*100)
    elseif not self.fit_to_height then
        fit_text="FIT: off in settings"
    end
    local crop_text="CROP: no ("..tostring(why)..")"
    if crop then
        crop_text=string.format("CROP: YES, %.1f%% larger",(crop.zoom-1)*100)
        local w=math.floor((crop.x1-crop.x0)*crop.zoom+0.5)
        local x=math.floor((sw-w)/2)
        local h=math.min(sh,toScreen(crop.bottom))
        for _,r in ipairs{{x,0,w,2},{x,h-2,w,2},{x,0,2,h},{x+w-2,0,2,h}} do
            bb:paintRect(r[1],r[2],r[3],r[4],Blitbuffer.COLOR_BLACK)
        end
    end
    local y=2
    for _,t in ipairs{crop_text, fit_text, "THIS SCREEN: "..self.arrival, next_text,
                      "SEPARATORS ON SCREEN: "..#gaps} do
        y=y+debugLabel(bb,t,math.floor(sw*0.02)+40,y)
    end
end

function SmartScroll:resetAtPage(page)
    self:buildLayout()
    self.page_cache={}
    self.render_cache={}
    self.render_cache_order={}
    self.history={}
    self.arrival="start"
    local pl=self:getPageLayout(page)
    self.current_y=pl and pl.y0 or 0
    -- If the physical image itself starts inside a separator, start at content.
    self.current_y=self:skipBlankAt(self.current_y)
    self:updateFitToHeight()
    UIManager:setDirty(self.ui.view.dialog,"full")
    self:schedulePreload()
end

function SmartScroll:hookPageTurns()
    if self._orig_goto_rel or not self.ui.paging then return end
    local plugin=self
    self._orig_goto_rel=self.ui.paging.onGotoViewRel
    self.ui.paging.onGotoViewRel=function(paging,diff,...)
        if plugin.is_enabled and not plugin.navigating and (diff==1 or diff==-1) then
            local handled
            if diff==1 then handled=plugin:nextScreen() else handled=plugin:prevScreen() end
            if handled then return true end
        end
        return plugin._orig_goto_rel(paging,diff,...)
    end
end
function SmartScroll:unhookPageTurns()
    if self._orig_goto_rel and self.ui and self.ui.paging then self.ui.paging.onGotoViewRel=self._orig_goto_rel end
    self._orig_goto_rel=nil
end

function SmartScroll:onReaderReady()
    self.ui.menu:registerToMainMenu(self)
    if not self.ui.paging or not self.ui.document or self.ui.document.is_reflowable then return end
    self:buildLayout()
    self.overlay=StripOverlay:new{plugin=self}
    self.ui.view:registerViewModule("smart_webtoon_scroll",self.overlay)
    self:hookPageTurns()
    if self.is_enabled then
        local open_at_end = G_reader_settings:readSetting("smart_webtoon_open_at_end")
        if open_at_end and open_at_end == self.ui.document.file then
            -- One-shot: clear before positioning, so a crash/reopen cannot
            -- unexpectedly force this document back to its end.
            G_reader_settings:delSetting("smart_webtoon_open_at_end")
            G_reader_settings:flush()
            self.page_cache={}
            self.render_cache={}
            self.render_cache_order={}
            local maxy=math.max(0,self.layout.total_h-Screen:getHeight())
            self.history={}
            self.arrival="end of previous chapter"
            self:setY(maxy)
        else
            self:resetAtPage(self.ui.paging.current_page or 1)
        end
    end
end

function SmartScroll:onPageUpdate(page)
    if self.navigating or not self.is_enabled then return end
    local pl=self:getPageLayout(page)
    if pl and (not self.current_y or self.current_y<pl.y0-Screen:getHeight() or self.current_y>pl.y1) then
        self:resetAtPage(page)
    end
end

function SmartScroll:showSettingsDialog(menu, group)
    local dlg
    local fit_reduction=math.floor((1-self.fit_min_scale)*1000+0.5)/10
    local definitions={
        detection={
            title=_("Detection"),
            fields={
                {key="search_range", description=_("Search range (%)"), value=math.floor(self.search_range*100+0.5), hint=_("Recommended: 40")},
                {key="min_gap_px", description=_("Min separator (px)"), value=self.min_gap_px, hint=_("Recommended: 22")},
                {key="white_threshold", description=_("White threshold"), value=self.white_threshold, hint=_("Recommended: 245")},
            },
        },
        navigation={
            title=_("Navigation"),
            fields={
                {key="overlap_ratio", description=_("Panel overlap (%)"), value=math.floor(self.overlap_ratio*1000+0.5)/10, hint=_("Recommended: 3.5")},
                {key="fit_reduction", description=_("Max Fit reduction (%)"), value=fit_reduction, hint=_("Recommended: 12")},
            },
        },
        layout={
            title=_("Performance & layout"),
            fields={
                {key="preload_pages", description=_("Preload pages"), value=self.preload_pages, hint=_("Recommended: 2")},
                {key="sidebar_ratio", description=_("Sidebar width (%)"), value=math.floor(self.sidebar_ratio*100+0.5), hint=_("Recommended: 10")},
                {key="top_padding_px", description=_("Top margin (px)"), value=self.top_padding_px, hint=_("Recommended: 3")},
            },
        },
    }
    local config=definitions[group] or definitions.detection
    local fields={}
    for _,item in ipairs(config.fields) do
        fields[#fields+1]={description=item.description, text=tostring(item.value), input_type="number", hint=item.hint}
    end
    dlg=MultiInputDialog:new{title=_("Scroll settings").." – "..config.title, fields=fields,
        buttons={{{text=_("Cancel"),callback=function() UIManager:close(dlg) end},{text=_("Save"),callback=function()
            local f=dlg:getFields()
            for i,item in ipairs(config.fields) do
                local value=tonumber(f[i]) or item.value
                if item.key=="search_range" then
                    self.search_range=math.max(.05,math.min(.45,value/100))
                elseif item.key=="min_gap_px" then
                    self.min_gap_px=math.max(2,value)
                elseif item.key=="white_threshold" then
                    self.white_threshold=math.max(0,math.min(255,value))
                elseif item.key=="overlap_ratio" then
                    self.overlap_ratio=math.max(0,math.min(.15,value/100))
                elseif item.key=="fit_reduction" then
                    local reduction=math.max(0,math.min(80,value))
                    self.fit_min_scale=1-(reduction/100)
                    self.fit_to_height=reduction>0
                elseif item.key=="preload_pages" then
                    self.preload_pages=math.max(0,math.min(10,math.floor(value)))
                elseif item.key=="sidebar_ratio" then
                    self.sidebar_ratio=math.max(.01,math.min(.20,value/100))
                elseif item.key=="top_padding_px" then
                    self.top_padding_px=math.max(0,math.min(40,math.floor(value)))
                end
            end
            self.page_cache={}; self.render_cache={}; self:saveSettings(); self:buildLayout(); self:resetAtPage(self.ui.paging.current_page or 1); UIManager:close(dlg)
            if menu then menu:updateItems() end
            UIManager:setDirty(self.ui.view.dialog,"full")
        end}}}}
    -- Keep a small scroll safeguard for short screens and large system fonts.
    local available_h=math.floor(Screen:getHeight()*0.92)
    local available_w=math.min(Screen:getWidth(),dlg.dialog_frame:getSize().w)
    if dlg.dialog_frame:getSize().h>available_h then
        local scroller=ScrollableContainer:new{dimen=Geom:new{w=available_w,h=available_h},dlg.dialog_frame}
        dlg[1][1]=scroller
        dlg.settings_scroller=scroller
    end
    UIManager:show(dlg); dlg:onShowKeyboard()
end

function SmartScroll:applyPreset(name)
    local presets = {
        palma = {
            sidebar_enabled = false,
            sidebar_ratio = 0.10,
            search_range = 0.40,
            fit_reduction = 15,
            preload_pages = 2,
            top_padding_px = 5,
        },
        libra_go7 = {
            sidebar_enabled = true,
            sidebar_ratio = 0.10,
            search_range = 0.40,
            fit_reduction = 30,
            preload_pages = 2,
            top_padding_px = 3,
        },
        clara_colour = {
            sidebar_enabled = true,
            sidebar_ratio = 0.10,
            search_range = 0.40,
            fit_reduction = 15,
            preload_pages = 1,
            top_padding_px = 3,
        },
    }
    local preset = presets[name]
    if not preset then return end

    self.sidebar_enabled = preset.sidebar_enabled
    self.sidebar_ratio = preset.sidebar_ratio
    self.search_range = preset.search_range
    self.fit_min_scale = 1 - preset.fit_reduction / 100
    self.fit_to_height = preset.fit_reduction > 0
    self.preload_pages = preset.preload_pages
    self.top_padding_px = preset.top_padding_px

    self.page_cache = {}
    self.render_cache = {}
    self.render_cache_order = {}
    self:saveSettings()
    self:buildLayout()
    self:resetAtPage(self.ui.paging.current_page or 1)
    UIManager:setDirty(self.ui.view.dialog, "full")
    UIManager:show(InfoMessage:new{text=_("Preset applied: ") .. name})
end

function SmartScroll:addToMainMenu(menu_items)
    menu_items.SmartWebtoonScroll={text=_("Smart Webtoon Scroll"),sorting_hint="typeset",sub_item_table={
        {text=_("Preset"),sub_item_table={
            {text=_("BOOX Palma 2 Pro"),callback=function() self:applyPreset("palma") end},
            {text=_("Kobo Libra Colour / BOOX Go 7"),callback=function() self:applyPreset("libra_go7") end},
            {text=_("Kobo Clara Colour"),callback=function() self:applyPreset("clara_colour") end},
        }},
        {text=_("Enable continuous strip"),checked_func=function() return self.is_enabled end,callback=function() self:onSmartWebtoonToggle() end},
        {text=_("Fit slightly oversized content to height"),checked_func=function() return self.fit_to_height end,callback=function() self.fit_to_height=not self.fit_to_height; self:saveSettings(); self:updateFitToHeight(); UIManager:setDirty(self.ui.view.dialog,"full") end},
        {text=_("Crop empty sides of single panels"),checked_func=function() return self.crop_sides end,callback=function() self.crop_sides=not self.crop_sides; self:saveSettings(); UIManager:setDirty(self.ui.view.dialog,"full") end},
        {text=_("Visual debug"),checked_func=function() return self.debug_overlay end,callback=function() self.debug_overlay=not self.debug_overlay; self:saveSettings(); UIManager:setDirty(self.ui.view.dialog,"full") end},
        {text=_("Sidebar"),checked_func=function() return self.sidebar_enabled end,callback=function() self.sidebar_enabled=not self.sidebar_enabled; self:saveSettings(); self:resetAtPage(self.ui.paging.current_page or 1) end},
        {text=_("Next smart screen"),callback=function() self:nextScreen() end},
        {text=_("Previous smart screen"),callback=function() self:prevScreen() end},
        {text=_("Scroll settings"),sub_item_table={
            {text=_("Detection"),callback=function(m) self:showSettingsDialog(m,"detection") end},
            {text=_("Navigation"),callback=function(m) self:showSettingsDialog(m,"navigation") end},
            {text=_("Performance & layout"),callback=function(m) self:showSettingsDialog(m,"layout") end},
        }},
        {text=_("Reset at current CBZ image"),callback=function() self:resetAtPage(self.ui.paging.current_page or 1) end},
        {text=_("About"),keep_menu_open=true,callback=function() UIManager:show(InfoMessage:new{text=_("Smart Webtoon Scroll treats the whole CBZ/CBR as one continuous vertical strip. Page turns use a flexible range to land just after nearby white or black separator bands. It does not try to recognize panels. If content or a physical image is only slightly taller than the screen, Fit-to-Height can shrink it up to the user-defined maximum reduction so it is shown completely; every forward destination that already lands inside a white/black separator skips only that contiguous blank area and starts at the first real content. If no safe separator exists, it splits the long panel with a small overlap.")}) end},
    }}
end

function SmartScroll:onCloseDocument()
    self:unhookPageTurns(); self.current_y=nil; self.history={}; self.page_cache={}; self.render_cache={}; self.layout=nil
    if self.ui and self.ui.view and self.ui.view.view_modules then self.ui.view.view_modules.smart_webtoon_scroll=nil end
end

return SmartScroll
