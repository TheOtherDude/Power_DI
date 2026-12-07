local mod = get_mod("Power_DI")
local PDI

--Datasource manager data structure--
local datasource_manager = {}
datasource_manager.datasource_templates = {}
datasource_manager.registered_datasources = {}
datasource_manager.registered_datasource_hooks = {}
datasource_manager.registered_extensions = {}
datasource_manager.extensions_by_name = {}
datasource_manager.observable_hook_outputs = {}
datasource_manager.session_datasource_proxies = {}
local activated_hooks = {}
local build_hook_callback

--Zero-GC reusable read-only row view for datasource extension capture callbacks--
local current_extension_row = nil
local extension_row_proxy = setmetatable({}, {
    __index = function(_, k)
        return current_extension_row and current_extension_row[k]
    end,
    __newindex = function()
        error("attempt to mutate read-only datasource row in extension capture", 2)
    end,
})

local ALLOWED_EXTENSION_VALUE_TYPES = {
    string = true,
    number = true,
    boolean = true,
}

local function create_read_only_hook_meta(hook_class, hook_method)
    local raw = {
        class = hook_class,
        method = hook_method,
    }
    return setmetatable({}, {
        __index = raw,
        __newindex = function()
            error("attempt to mutate read-only hook metadata in extension capture", 2)
        end,
    })
end

--Validate a returned extension record and copy scalar fields into a fresh table--
local function sanitize_extension_record(result, parent_index)
    if type(result) ~= "table" then
        return nil, "returned non-table value ("..type(result)..")"
    end
    if getmetatable(result) ~= nil then
        return nil, "returned table with a metatable (must return a plain table)"
    end

    local record = nil
    for k, v in pairs(result) do
        if type(k) ~= "string" then
            return nil, "returned non-string key ("..type(k)..")"
        elseif k == "source_index" then
            return nil, "must not set reserved key source_index"
        elseif not ALLOWED_EXTENSION_VALUE_TYPES[type(v)] then
            return nil, "field \""..k.."\" has unsupported type \""..type(v).."\" (only string, number, boolean allowed)"
        end
        if not record then
            record = { source_index = parent_index }
        end
        record[k] = v
    end

    return record, nil
end

--Function to get active datasource table--
local function get_session_datasource(datasource_name)
    local datasources = PDI.data.session_data and PDI.data.session_data.datasources
    return datasources and datasources[datasource_name]
end

datasource_manager.get_session_datasource = get_session_datasource

datasource_manager.get_datasource_getter = function(datasource_name)
    if type(datasource_name) ~= "string" then
        error("datasource_name must be a string")
    end
    return callback(get_session_datasource, datasource_name)
end

--Register a sparse datasource extension on an append-only hook-driven parent datasource--
datasource_manager.register_extension = function(extension_template)
    if type(extension_template) ~= "table" then
        error("Extension template must be a table")
    end
    local name = extension_template.name
    local extends = extension_template.extends
    local capture = extension_template.capture
    local parent = type(extends) == "string" and datasource_manager.registered_datasources[extends] or nil
    local hook_entries = type(extends) == "string" and datasource_manager.observable_hook_outputs[extends] or nil
    if type(name) ~= "string" or name == "" then
        error("Extension template is missing a valid name")
    elseif not parent then
        error("Parent datasource \""..tostring(extends).."\" not found")
    elseif parent.storage ~= "append_array" then
        error("Parent datasource \""..extends.."\" uses storage \""..tostring(parent.storage).."\" and cannot be extended with indexed datasource extensions")
    elseif not hook_entries or #hook_entries == 0 then
        error("Parent datasource \""..extends.."\" has no observable recording hooks and cannot be extended")
    elseif type(capture) ~= "function" then
        error("Extension \""..name.."\" must supply a capture function")
    end

    local getter = datasource_manager.register_datasource({
        name = name,
        storage = "append_array",
        auto_save_mode = "append_array",
        row_weight = extension_template.row_weight,
        hook_templates = {},
        _extends = extends,
    })

    local descriptor = {
        name = name,
        extends = extends,
        capture = capture,
        get_table = getter,
        disabled_for_session = false,
    }

    local list = datasource_manager.registered_extensions[extends]
    if not list then
        list = {}
        datasource_manager.registered_extensions[extends] = list
    end
    list[#list + 1] = descriptor
    datasource_manager.extensions_by_name[name] = descriptor

    for i = 1, #hook_entries do
        local entry = hook_entries[i]
        entry.slot_list[entry.slot_index] = build_hook_callback(entry)
    end

    return getter
end

--Reset per-session circuit breakers for all datasource extensions--
datasource_manager.reset_extension_breakers = function()
    for _, list in pairs(datasource_manager.registered_extensions) do
        for i = 1, #list do
            list[i].disabled_for_session = false
        end
    end
end

--Prune trailing or out-of-order extension entries whose source_index exceeds parent length--
datasource_manager.prune_extension_datasources = function(session)
    local datasources = session and session.datasources
    if type(datasources) ~= "table" then
        return
    end
    for parent_name, list in pairs(datasource_manager.registered_extensions) do
        local parent_table = datasources[parent_name]
        local parent_len = type(parent_table) == "table" and #parent_table or 0
        for i = 1, #list do
            local ext = list[i]
            local ext_table = datasources[ext.name]
            if type(ext_table) == "table" and #ext_table > 0 then
                local prev_src = 0
                local valid_len = 0
                for j = 1, #ext_table do
                    local row = ext_table[j]
                    local src = type(row) == "table" and row.source_index or nil
                    if type(src) == "number" and src > prev_src and src <= parent_len then
                        prev_src = src
                        valid_len = j
                    else
                        break
                    end
                end
                local original_len = #ext_table
                if valid_len < original_len then
                    for j = original_len, valid_len + 1, -1 do
                        ext_table[j] = nil
                    end
                    mod:warning("Pruned %d invalid/trailing '%s' extension rows (parent '%s' length=%d)",
                        original_len - valid_len, ext.name, parent_name, parent_len)
                end
            end
        end
    end
end

--Dispatch datasource extensions after appending a vanilla parent row--
datasource_manager.dispatch_extensions = function(parent_name, row, parent_index, hook_meta, ...)
    local list = datasource_manager.registered_extensions[parent_name]
    if not list or #list == 0 then
        return
    end
    local prev_row = current_extension_row
    current_extension_row = row
    for i = 1, #list do
        local ext = list[i]
        if not ext.disabled_for_session then
            local ok, result = pcall(ext.capture, extension_row_proxy, hook_meta, ...)
            if not ok then
                ext.disabled_for_session = true
                mod:error("Datasource extension '%s' (extends '%s') failed and was disabled for this session: %s",
                    ext.name, parent_name, tostring(result))
            elseif result ~= nil then
                local record, validation_err = sanitize_extension_record(result, parent_index)
                if validation_err then
                    ext.disabled_for_session = true
                    mod:error("Datasource extension '%s' (extends '%s') %s; disabled for this session",
                        ext.name, parent_name, validation_err)
                elseif record then
                    local output = ext.get_table()
                    if output then
                        output[#output + 1] = record
                    end
                end
            end
        end
    end
    current_extension_row = prev_row
end

--Build zero-overhead unextended callback or append-detecting wrapper for a registered hook entry--
build_hook_callback = function(entry)
    local watched = {}
    for i = 1, #entry.outputs do
        local out_name = entry.outputs[i]
        local list = datasource_manager.registered_extensions[out_name]
        if list and #list > 0 then
            watched[#watched + 1] = out_name
        end
    end

    local raw_fn = entry.hook_function
    if #watched == 0 then
        return raw_fn
    end

    local hook_meta = entry.hook_meta
    if #watched == 1 then
        local target_name = watched[1]
        return function(...)
            local tbl = get_session_datasource(target_name)
            local before_len = tbl and #tbl or 0
            raw_fn(...)
            local after_tbl = tbl or get_session_datasource(target_name)
            local after_len = after_tbl and #after_tbl or 0
            if after_len > before_len then
                for idx = before_len + 1, after_len do
                    datasource_manager.dispatch_extensions(target_name, after_tbl[idx], idx, hook_meta, ...)
                end
            end
        end
    end

    local watched_count = #watched
    local tables = {}
    local before_lens = {}
    return function(...)
        for i = 1, watched_count do
            local tbl = get_session_datasource(watched[i])
            tables[i] = tbl
            before_lens[i] = tbl and #tbl or 0
        end
        raw_fn(...)
        for i = 1, watched_count do
            local target_name = watched[i]
            local after_tbl = tables[i] or get_session_datasource(target_name)
            local after_len = after_tbl and #after_tbl or 0
            local before_len = before_lens[i]
            tables[i] = nil
            if after_len > before_len then
                for idx = before_len + 1, after_len do
                    datasource_manager.dispatch_extensions(target_name, after_tbl[idx], idx, hook_meta, ...)
                end
            end
        end
    end
end

--Initializing the component, loads and registers the datasource templates--
datasource_manager.init = function(input_table)
    PDI = input_table
    local return_value = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\templates\datasource_templates]])
    local datasource_templates = return_value.datasource_templates
    local data_locations = return_value.data_locations

    for _, datasource_template in ipairs(datasource_templates) do
        local datasource_name = datasource_template.name
        data_locations[datasource_name] = mod.datasources.register_datasource(datasource_template)
    end
end

--Function to get a list of the available datasources, accessible via the API--
datasource_manager.get_available_datasources = function()
    local output = {}
    local registered_datasources = datasource_manager.registered_datasources
    for datasource_name, _ in pairs(registered_datasources) do
        output[#output+1] = datasource_name
    end
    table.sort(output)
    return output
end

--Internal function to register datasources, accessible via the API--
datasource_manager.register_datasource = function(datasource_template)
    local datasource_name = datasource_template.name
    if not datasource_name then
        error("Template is missing datasource name")
    elseif datasource_manager.registered_datasources[datasource_name] then
        error("data source with the name \""..datasource_name.."\" already exists")
    end

    if datasource_template.storage ~= nil then
        if datasource_template.storage ~= "append_array" and datasource_template.storage ~= "map" then
            error("Invalid storage mode \""..tostring(datasource_template.storage).."\" for datasource \""..datasource_name.."\"")
        end
    elseif datasource_template.auto_save_mode == "snapshot" then
        datasource_template.storage = "map"
    else
        datasource_template.storage = "append_array"
    end

    datasource_manager.registered_datasources[datasource_name] = datasource_template

    local active_session = PDI and PDI.data and PDI.data.session_data
    if active_session then
        active_session.datasources = active_session.datasources or {}
        active_session.datasources[datasource_name] = active_session.datasources[datasource_name] or {}
    end

    local hook_templates = datasource_template.hook_templates

    if hook_templates and next(hook_templates) then
        for _, hook_template in ipairs(hook_templates) do
            datasource_manager.register_datasource_hook(hook_template, datasource_name)
        end        
    end

    return callback(get_session_datasource, datasource_name)
end

--Function to register the hook templates found in the datasource templates--
datasource_manager.register_datasource_hook = function(hook_template, owner_name)

    local registered_datasource_hooks = datasource_manager.registered_datasource_hooks
    local hook_class = hook_template.hook_class
    local hook_functions = hook_template.hook_functions
    local additional_outputs = hook_template.additional_outputs

    local outputs = {}
    local output_seen = {}
    if type(owner_name) == "string" and owner_name ~= "" then
        outputs[#outputs + 1] = owner_name
        output_seen[owner_name] = true
    end
    if type(additional_outputs) == "table" then
        for i = 1, #additional_outputs do
            local out_name = additional_outputs[i]
            if type(out_name) == "string" and out_name ~= "" and not output_seen[out_name] then
                output_seen[out_name] = true
                outputs[#outputs + 1] = out_name
            end
        end
    end

    registered_datasource_hooks[hook_class] = registered_datasource_hooks[hook_class] or {}

    local registered_hook_class = registered_datasource_hooks[hook_class]

    for hook_function_name, hook_function in pairs(hook_functions) do
        registered_hook_class[hook_function_name] = registered_hook_class[hook_function_name] or {}
        local registered_functions = registered_hook_class[hook_function_name]
        local slot_index = #registered_functions + 1
        local entry = {
            owner = owner_name,
            outputs = outputs,
            hook_class = hook_class,
            hook_method = hook_function_name,
            hook_meta = create_read_only_hook_meta(hook_class, hook_function_name),
            hook_function = hook_function,
            slot_list = registered_functions,
            slot_index = slot_index,
        }
        registered_functions[slot_index] = build_hook_callback(entry)
        for i = 1, #outputs do
            local out_name = outputs[i]
            local list = datasource_manager.observable_hook_outputs[out_name]
            if not list then
                list = {}
                datasource_manager.observable_hook_outputs[out_name] = list
            end
            list[#list + 1] = entry
        end
    end
end

--Function to activate all the datasource hooks--
datasource_manager.activate_hooks = function()

    local registered_datasource_hooks = datasource_manager.registered_datasource_hooks

    for hook_class, hook_functions in pairs(registered_datasource_hooks) do
        local activated = activated_hooks[hook_class] or {}
        activated_hooks[hook_class] = activated
        for hook_function_name, registered_functions in pairs(hook_functions) do
            if not activated[hook_function_name] then
                mod:hook(hook_class, hook_function_name, function(func, ...)
                    for _, hook_function in ipairs(registered_functions) do
                        hook_function(...)
                    end
                    return func(...)
                end)
                activated[hook_function_name] = true
            end
        end
    end
end

--Fill missing tables for new sessions and sessions saved with fewer datasources.
datasource_manager.add_datasources = function(session)
    session.datasources = session.datasources or {}

    for _, datasource_template in pairs(datasource_manager.registered_datasources) do
        local datasource_name = datasource_template.name
        session.datasources[datasource_name] = session.datasources[datasource_name] or {}
    end
end

--Function to clear the cache used by some datasource functions--
datasource_manager.clear_cache = function()
    for k, v in pairs(mod.cache) do
        mod.cache[k] = {}
    end
end

return datasource_manager
