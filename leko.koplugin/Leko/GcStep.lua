--[[--
分段增量 GC。

Kindle 上整堆 `collectgarbage("collect")` 常见 200–800ms，而这几次调用恰好都
压在「读者刚点完、正等结果」的路径上（开书收尾、封面解码），表现为屏幕完全
不响应。这里把它拆成若干帧，每帧只走一个定量 step，走完再执行真正的活。

调用方拿到的是「活已经跑了」这件事，只是被推迟了几十毫秒 —— 而屏幕在这几十
毫秒里是活的（每帧都会回到 UIManager）。
]]--

local UIManager = require("ui/uimanager")

local GcStep = {
    -- 每帧预算：180KB 左右在 Kindle 上约 20–40ms，够快也不至于掉帧。
    step_kb = 180,
    frames = 4,
    interval = 0.04,
}

--- 分若干帧走完 GC，然后调用 work()。
-- work 只会在最后一帧被调用一次。
function GcStep:before(work, options)
    options = options or {}
    local frames = math.max(1, tonumber(options.frames) or self.frames)
    local step_kb = tonumber(options.step_kb) or self.step_kb
    local interval = tonumber(options.interval) or self.interval
    local remaining = frames
    local function tick()
        remaining = remaining - 1
        if remaining > 0 then pcall(collectgarbage, "step", step_kb) end
        if remaining > 0 then
            UIManager:scheduleIn(interval, tick)
            return
        end
        if type(work) == "function" then work() end
    end
    tick()
end

--- 只做一次轻量 step（周期任务用，避免攒成大停顿）。
function GcStep:step()
    pcall(collectgarbage, "step", self.step_kb)
end

return GcStep
