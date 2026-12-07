local mod = get_mod("Power_DI")
local PDI
local coroutine_manager = {}

local queue = {}
local max_cycles = mod:get("max_cycles")
local yield_counter = 0

--Function to handle the coroutine queue--
local function iterate_queue()
    local item = queue[1]
    if item then
        local metrics = item.metrics
        local slice_t0 = metrics and os.clock() or nil
        local status, output = coroutine.resume(item.co)
        if metrics then
            local slice_ms = (os.clock() - slice_t0) * 1000
            metrics.work_ms = metrics.work_ms + slice_ms
            if slice_ms > metrics.max_slice_ms then
                metrics.max_slice_ms = slice_ms
            end
            metrics.slices = metrics.slices + 1
            local mem_kb = collectgarbage("count")
            if mem_kb > metrics.peak_kb then
                metrics.peak_kb = mem_kb
            end
        end
        if status == true then
            if coroutine.status(item.co) == "dead" then
                table.remove(queue, 1)
                item.promise:resolve(output)
            end
        elseif status == false then
            table.remove(queue, 1)
            local error_table = {
                error = output,
                stacktrace = debug.traceback(item.co)
            }
            PDI.debug("Coroutine", error_table)
            item.promise:reject(error_table)
        end
    end
end

--Initializing module--
coroutine_manager.init = function (input_table)
    PDI = input_table
    coroutine_manager.max_cycles = mod:get("max_cycles")
end

--Update function--
coroutine_manager.update = function()
    iterate_queue()
end

--Function to create a new coroutine, returns a promise--
coroutine_manager.new = function(fn, ...)
    local coroutine_function = callback(fn,...)
    local co = coroutine.create(coroutine_function)
    local promise = PDI.promise:new()
    local first_arg = select(1, ...)
    local temp_table = {}
    temp_table.co = co
    temp_table.promise = promise
    if type(first_arg) == "table" and first_arg._metrics then
        temp_table.metrics = first_arg._metrics
    end
    table.insert(queue, temp_table)
    return promise
end

--Function to check if the coroutine must yield--
coroutine_manager.must_yield = function()
    yield_counter = yield_counter + 1
    if yield_counter >= max_cycles then
        yield_counter = 0
        return true
    end
    return false
end

--Function to set the max cycles--
coroutine_manager.set_max_cycles = function (value)
    max_cycles = value
end
return coroutine_manager