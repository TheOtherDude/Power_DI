local mod = get_mod("Power_DI")
local DMF = get_mod("DMF")
local PDI
local auto_save_setting = mod:get("auto_save")
local auto_save_interval = mod:get("auto_save_interval")
local save_manager = {}
save_manager.queue = {}

local AUTO_SAVE_VERSION = 2
local MANIFEST_SLOTS = {
    a = "auto_save_manifest_a",
    b = "auto_save_manifest_b",
}

local APPEND_ARRAY_DATASOURCES = {
    AttackReportManager = true,
    BossSystem = true,
    HealthStationSystem = true,
    HuskCoherencyExtension = true,
    InteracteeSystem = true,
    LuggableSocketSystem = true,
    MinionBuffExtension = true,
    MinionDeathManager = true,
    MinionSuppressionHuskExtension = true,
    PickupAnimationSystem = true,
    PickupSystem = true,
    PlayerAbilities = true,
    PlayerBlockedAttacks = true,
    PlayerBuffExtension = true,
    PlayerHuskVisualLoadoutExtension = true,
    PlayerSuppressionExtension = true,
    PlayerUnitMoodExtension = true,
    PlayerUnitStatus = true,
    Players = true,
    ServoSkullEvents = true,
    SmartTagSystem = true,
    VisualLoadoutSystem = true,
}

local ROW_WEIGHTS = {}

local max_weight_per_part = 500

local auto_save_data = nil
local auto_save_recovery_meta = nil
local auto_save_generation = 0
local init_promise = nil

local active_session_id = nil
local active_slot = nil
local commit_seq = 0
local next_checkpoint_id = 1
local committed_checkpoints = {}
local last_saved_index = {}
local last_auto_save_time = nil

local writer_queue = {}
local writer_active = false
local enqueue_writer_job

save_manager.last_timing = nil

--Function to set auto save--
save_manager.set_auto_save = function(value)
    auto_save_setting = value
end

--Function to set auto save interval--
save_manager.set_auto_save_interval = function(value)
    auto_save_interval = value
end

--Allow tuning/testing the per-part row weight budget--
save_manager.set_max_weight_per_part = function(value)
    if type(value) == "number" and value >= 1 then
        max_weight_per_part = value
    end
end

--Function that returns the currently loaded session id--
local function get_loaded_session_id()
    local session_id = PDI.data.session_data and PDI.data.session_data.info and PDI.data.session_data.info.session_id
    return session_id
end

--Table for filenames--
save_manager.filenames = {
    ["save_data"] = "power_di",
    ["session_data"] = get_loaded_session_id,
    ["lookup_data"] = "lookup_tables_"..mod.version.."_v"..APPLICATION_SETTINGS.game_version,
    ["game_lookup_tables"] = "game_lookup_tables_v"..APPLICATION_SETTINGS.game_version
}

--Function to clean a string to comply with the stingray save functions--
local function clean_string(input_string)
    local output_string = input_string:lower():gsub("[%p%c%s]","_")
    return output_string
end

local function resolve_filename(file_or_table_name)
    local mapped = save_manager.filenames[file_or_table_name]
    if mapped then
        if type(mapped) == "function" then
            return mapped()
        end
        return mapped
    end
    return file_or_table_name
end

local function resolved_promise(value)
    local p = PDI.promise:new()
    p:resolve(value)
    return p
end

local function rejected_promise(err)
    local p = PDI.promise:new()
    p:reject(err)
    return p
end

local function inactive_slot()
    if active_slot == "a" then
        return "b"
    end
    return "a"
end

local function allocate_next_seq()
    commit_seq = commit_seq + 1
    return commit_seq
end

local function copy_checkpoints(list)
    local out = {}
    for i = 1, #(list or {}) do
        local item = list[i]
        out[i] = {
            id = item.id,
            parts = item.parts,
            commit_seq = item.commit_seq,
        }
    end
    return out
end

local function sorted_keys(tbl)
    local keys = {}
    for k in pairs(tbl) do
        keys[#keys + 1] = k
    end
    table.sort(keys)
    return keys
end

local function get_datasource_mode(name)
    local reg = PDI.datasource_manager and PDI.datasource_manager.registered_datasources
    local tmpl = reg and reg[name]
    if tmpl and (tmpl.auto_save_mode == "append_array" or tmpl.auto_save_mode == "snapshot") then
        return tmpl.auto_save_mode
    end
    if APPEND_ARRAY_DATASOURCES[name] then
        return "append_array"
    end
    return "snapshot"
end

local function get_row_weight(name)
    local reg = PDI.datasource_manager and PDI.datasource_manager.registered_datasources
    local tmpl = reg and reg[name]
    if tmpl and type(tmpl.row_weight) == "number" and tmpl.row_weight >= 1 then
        return tmpl.row_weight
    end
    return ROW_WEIGHTS[name] or 1
end

local function shallow_copy_array(arr)
    local out = {}
    for i = 1, #arr do
        out[i] = arr[i]
    end
    return out
end

local function part_filename(checkpoint_id, part_index)
    return "auto_save_c"..tostring(checkpoint_id).."_p"..tostring(part_index)
end

local function snapshot_filename(slot, source_index)
    return "auto_save_snap_"..slot.."_"..tostring(source_index)
end

--Function that handles the save queue--
local function handle_queue()
    for k = #save_manager.queue, 1, -1 do
        local v = save_manager.queue[k]
        local save_progress = SaveSystem.progress(v.token)
        if save_progress and save_progress.done then
            SaveSystem.close(v.token)
            table.remove(save_manager.queue, k)
            if save_progress.error then
                v.promise:reject(save_progress.error)
            elseif save_progress.data ~= nil then
                v.promise:resolve(save_progress.data)
            else
                v.promise:resolve(true)
            end
        end
    end
end

--Function to save a table to disk, returns a promise (resolves filename at call time)--
save_manager.save = function(file_or_table_name, table_data)
    local filename = resolve_filename(file_or_table_name)
    if type(filename) ~= "string" or filename == "" then
        return rejected_promise("Invalid save filename for " .. tostring(file_or_table_name))
    end
    local promise = PDI.promise:new()
    local temp_table = {}
    temp_table.token = SaveSystem.auto_save(clean_string(filename), table_data)
    temp_table.promise = promise
    table.insert(save_manager.queue, temp_table)
    return promise
end

save_manager.save_user_data = function()
    return save_manager.save("save_data", PDI.data.save_data)
end

save_manager.save_session_data = function()
    local bound_session = PDI.data.session_data
    local bound_session_id = bound_session and bound_session.info and bound_session.info.session_id
    if not bound_session_id or bound_session_id == "local" then
        return resolved_promise(false)
    end
    -- Active mission: serialize through writer and stamp watermark so older checkpoints cannot roll it back
    if bound_session_id == active_session_id then
        return enqueue_writer_job(function()
            local watermark = allocate_next_seq()
            bound_session.info.auto_save_watermark = watermark
            if PDI.data.save_data and PDI.data.save_data.sessions then
                PDI.data.save_data.sessions[bound_session_id] = bound_session.info
            end
            return save_manager.save(bound_session_id, bound_session)
        end)
    end
    -- Historical session in report UI: bind filename directly without touching active mission sequence
    return save_manager.save(bound_session_id, bound_session)
end

--Function to load a file from disk, returns a promise--
save_manager.load = function(file_or_table_name)
    local filename = resolve_filename(file_or_table_name)
    if type(filename) ~= "string" or filename == "" then
        return rejected_promise("Invalid load filename for " .. tostring(file_or_table_name))
    end
    local promise = PDI.promise:new()
    local temp_table = {}
    temp_table.token = SaveSystem.auto_load(clean_string(filename))
    temp_table.promise = promise
    table.insert(save_manager.queue, temp_table)
    return promise
end

--Function to save multiple tables at the same time, returns a promise--
save_manager.save_multiple = function(input_table)
    local promises = {}
    for table_key, table_value in pairs(input_table) do
        promises[#promises + 1] = save_manager.save(table_key, table_value)
    end
    if #promises == 0 then
        return resolved_promise(true)
    end
    return PDI.promise.all(unpack(promises))
end

--Single serialized writer queue for checkpoints, full saves, and retirements--
local pump_writer_queue
pump_writer_queue = function()
    if writer_active or #writer_queue == 0 then
        return
    end
    writer_active = true
    local job = table.remove(writer_queue, 1)

    local ok, job_promise = pcall(job.run)
    if not ok then
        writer_active = false
        job.promise:reject(job_promise)
        pump_writer_queue()
        return
    end

    job_promise:next(
        function(result)
            writer_active = false
            job.promise:resolve(result)
            pump_writer_queue()
        end,
        function(err)
            writer_active = false
            job.promise:reject(err)
            pump_writer_queue()
        end
    )
end

enqueue_writer_job = function(fn)
    local promise = PDI.promise:new()
    writer_queue[#writer_queue + 1] = {
        run = fn,
        promise = promise,
    }
    pump_writer_queue()
    return promise
end

local function run_sequential_promises(items, step_fn)
    local index = 0
    local function next_step()
        index = index + 1
        if index > #items then
            return resolved_promise(true)
        end
        return step_fn(items[index], index):next(function(cont)
            if cont == false then
                return false
            end
            return next_step()
        end)
    end
    return next_step()
end

--Reset in-memory auto-save state for a brand-new session--
save_manager.begin_session = function(session)
    local session_id = session and session.info and session.info.session_id
    auto_save_generation = auto_save_generation + 1
    active_session_id = session_id
    active_slot = nil
    commit_seq = (session and session.info and session.info.auto_save_watermark) or 0
    next_checkpoint_id = 1
    committed_checkpoints = {}
    last_saved_index = {}
    last_auto_save_time = nil
end

--Seed in-memory auto-save state when resuming an existing session--
save_manager.seed_auto_save_state = function(session, recovery_meta)
    local session_id = session and session.info and session.info.session_id
    local base_watermark = (session and session.info and session.info.auto_save_watermark) or 0
    auto_save_generation = auto_save_generation + 1

    if recovery_meta and recovery_meta.session_id == session_id then
        active_session_id = session_id
        commit_seq = math.max(base_watermark, recovery_meta.highest_commit_seq or 0)
        active_slot = recovery_meta.recovered_active_slot
        committed_checkpoints = copy_checkpoints(recovery_meta.checkpoints)
        next_checkpoint_id = recovery_meta.next_checkpoint_id or (#committed_checkpoints + 1)
        last_saved_index = {}
        for name, tbl in pairs(session and session.datasources or {}) do
            if type(tbl) == "table" and get_datasource_mode(name) == "append_array" then
                last_saved_index[name] = #tbl
            end
        end
    elseif active_session_id == session_id and session_id ~= nil then
        -- Same-process reconnect to the live session: preserve slot, chain, and committed cursors
        commit_seq = math.max(commit_seq, base_watermark)
    else
        active_session_id = session_id
        commit_seq = base_watermark
        active_slot = nil
        committed_checkpoints = {}
        next_checkpoint_id = 1
        last_saved_index = {}
        for name, tbl in pairs(session and session.datasources or {}) do
            if type(tbl) == "table" and get_datasource_mode(name) == "append_array" then
                last_saved_index[name] = #tbl
            end
        end
    end

    last_auto_save_time = nil
end

--Build lightweight part descriptors (end indices only); materialize each part's rows lazily on its frame--
local function plan_append_parts(session)
    local datasources = session.datasources or {}
    local names = sorted_keys(datasources)
    local part_plans = {}
    local current_ops = {}
    local current_weight = 0
    local captured_cursors = {}

    local function flush_part()
        if #current_ops > 0 then
            part_plans[#part_plans + 1] = current_ops
            current_ops = {}
            current_weight = 0
        end
    end

    for i = 1, #names do
        local name = names[i]
        local tbl = datasources[name]
        if type(tbl) == "table" and get_datasource_mode(name) == "append_array" then
            local cursor = last_saved_index[name] or 0
            local len = #tbl
            if len < cursor then
                -- Unexpected shrink/reset: capture immediately as an atomic replace op in its own part
                flush_part()
                current_ops[#current_ops + 1] = {
                    source = name,
                    op = "replace",
                    rows = shallow_copy_array(tbl),
                }
                flush_part()
                captured_cursors[name] = len
            elseif len > cursor then
                local weight_per_row = get_row_weight(name)
                local pos = cursor + 1
                while pos <= len do
                    local remaining_budget = max_weight_per_part - current_weight
                    if remaining_budget < weight_per_row and #current_ops > 0 then
                        flush_part()
                        remaining_budget = max_weight_per_part
                    end
                    local max_rows = math.max(1, math.floor(remaining_budget / weight_per_row))
                    local slice_end = math.min(len, pos + max_rows - 1)
                    current_ops[#current_ops + 1] = {
                        source = name,
                        op = "append",
                        start_index = pos,
                        end_index = slice_end,
                    }
                    current_weight = current_weight + ((slice_end - pos + 1) * weight_per_row)
                    pos = slice_end + 1
                    if current_weight >= max_weight_per_part then
                        flush_part()
                    end
                end
                captured_cursors[name] = len
            end
        end
    end

    flush_part()
    return part_plans, captured_cursors
end

local function materialize_append_part(session, session_id, seq, checkpoint_id, part_index, part_count, op_plans)
    local datasources = session.datasources or {}
    local ops = {}
    for i = 1, #op_plans do
        local plan = op_plans[i]
        if plan.op == "replace" then
            ops[#ops + 1] = {
                source = plan.source,
                op = "replace",
                rows = plan.rows,
            }
        else
            local tbl = datasources[plan.source] or {}
            local rows = {}
            for idx = plan.start_index, plan.end_index do
                rows[#rows + 1] = tbl[idx]
            end
            ops[#ops + 1] = {
                source = plan.source,
                op = "append",
                start_index = plan.start_index,
                rows = rows,
            }
        end
    end
    return {
        version = AUTO_SAVE_VERSION,
        session_id = session_id,
        commit_seq = seq,
        checkpoint_id = checkpoint_id,
        part_index = part_index,
        part_count = part_count,
        ops = ops,
    }
end

local function collect_snapshot_sources(session)
    local datasources = session.datasources or {}
    local names = sorted_keys(datasources)
    local non_empty = {}
    local empty = {}
    for i = 1, #names do
        local name = names[i]
        local tbl = datasources[name]
        if type(tbl) == "table" and get_datasource_mode(name) == "snapshot" then
            if next(tbl) ~= nil then
                non_empty[#non_empty + 1] = name
            else
                empty[#empty + 1] = name
            end
        end
    end
    return non_empty, empty
end

--Enqueue an incremental checkpoint through the serialized writer--
local function enqueue_checkpoint(session, gameplay_time)
    local session_id = session and session.info and session.info.session_id
    if not session_id or session_id == "local" then
        return resolved_promise(false)
    end
    local generation = auto_save_generation

    return enqueue_writer_job(function()
        if generation ~= auto_save_generation or session ~= PDI.data.session_data then
            return resolved_promise(false)
        end

        local seq = allocate_next_seq()
        local checkpoint_id = next_checkpoint_id
        local target_slot = inactive_slot()

        local plan_t0 = os.clock()
        local part_plans, captured_cursors = plan_append_parts(session)
        local plan_ms = (os.clock() - plan_t0) * 1000
        local snapshot_sources, empty_snapshot_sources = collect_snapshot_sources(session)
        local part_count = #part_plans

        if part_count == 0 and #snapshot_sources == 0 and #empty_snapshot_sources == 0 then
            last_auto_save_time = gameplay_time
            return resolved_promise(false)
        end

        local timing = {
            commit_seq = seq,
            checkpoint_id = checkpoint_id,
            plan_ms = plan_ms,
            append_part_ms = {},
            snapshot_ms = {},
            manifest_ms = 0,
        }

        local function still_valid()
            return generation == auto_save_generation and session == PDI.data.session_data
        end

        -- 1. Materialize and submit bounded append parts sequentially (one part per frame/resolve)
        return run_sequential_promises(part_plans, function(op_plans, idx)
            if not still_valid() then
                return resolved_promise(false)
            end
            local t0 = os.clock()
            local part = materialize_append_part(session, session_id, seq, checkpoint_id, idx, part_count, op_plans)
            local p = save_manager.save(part_filename(checkpoint_id, idx), part)
            timing.append_part_ms[idx] = (os.clock() - t0) * 1000
            return p
        end):next(function(cont)
            if cont == false or not still_valid() then
                return false
            end
            -- 2. Submit non-empty snapshot datasources sequentially AFTER append parts (one per frame/resolve)
            return run_sequential_promises(snapshot_sources, function(source_name, idx)
                if not still_valid() then
                    return resolved_promise(false)
                end
                local live_tbl = session.datasources and session.datasources[source_name] or {}
                local payload = {
                    version = AUTO_SAVE_VERSION,
                    session_id = session_id,
                    commit_seq = seq,
                    source = source_name,
                    rows = live_tbl,
                }
                local t0 = os.clock()
                local p = save_manager.save(snapshot_filename(target_slot, idx), payload)
                timing.snapshot_ms[source_name] = (os.clock() - t0) * 1000
                return p
            end)
        end):next(function(cont)
            if cont == false or not still_valid() then
                return false
            end
            -- 3. Commit A/B manifest to inactive slot
            local next_checkpoints = copy_checkpoints(committed_checkpoints)
            if part_count > 0 then
                next_checkpoints[#next_checkpoints + 1] = {
                    id = checkpoint_id,
                    parts = part_count,
                    commit_seq = seq,
                }
            end
            local manifest = {
                version = AUTO_SAVE_VERSION,
                session_id = session_id,
                commit_seq = seq,
                retired = false,
                snapshot_slot = target_slot,
                snapshot_sources = snapshot_sources,
                empty_snapshot_sources = empty_snapshot_sources,
                checkpoints = next_checkpoints,
            }
            local t0 = os.clock()
            local p = save_manager.save(MANIFEST_SLOTS[target_slot], manifest)
            timing.manifest_ms = (os.clock() - t0) * 1000
            return p:next(function()
                if not still_valid() then
                    return false
                end
                active_slot = target_slot
                committed_checkpoints = next_checkpoints
                if part_count > 0 then
                    next_checkpoint_id = checkpoint_id + 1
                end
                for name, end_idx in pairs(captured_cursors) do
                    last_saved_index[name] = end_idx
                end
                last_auto_save_time = gameplay_time
                save_manager.last_timing = timing
                PDI.debug("auto_save_commit", timing)
                return true
            end)
        end):next(nil, function(err)
            -- Back off until the next interval on failure so persistent I/O errors don't spin every frame
            last_auto_save_time = gameplay_time
            return rejected_promise(err)
        end)
    end)
end

--Expose checkpoint trigger for testing--
save_manager.trigger_auto_save = function(gameplay_time)
    local session = PDI.data.session_data
    return enqueue_checkpoint(session, gameplay_time or (mod.utilities and mod.utilities.get_gameplay_time()) or 0)
end

--Function that auto saves every interval while in a mission--
local function auto_save()
    if not auto_save_setting then
        return
    end
    if not PDI.utilities.in_game() then
        return
    end
    local session = PDI.data.session_data
    local session_id = session and session.info and session.info.session_id
    if not session_id or session_id == "local" or active_session_id ~= session_id then
        return
    end

    local gameplay_time = mod.utilities.get_gameplay_time()
    if type(gameplay_time) ~= "number" or gameplay_time <= 0 then
        return
    end

    local interval = (type(auto_save_interval) == "number" and auto_save_interval > 0) and auto_save_interval or 60
    if last_auto_save_time == nil then
        last_auto_save_time = gameplay_time >= interval and gameplay_time or 0
    end

    if writer_active or #writer_queue > 0 then
        return
    end

    if gameplay_time - last_auto_save_time >= interval then
        enqueue_checkpoint(session, gameplay_time)
    end
end

--Serialized full save with durable auto_save_watermark and enqueue-time filename binding--
save_manager.enqueue_full_save = function(session, save_data)
    local session_id = session and session.info and session.info.session_id
    if not session_id or session_id == "local" then
        return resolved_promise(false)
    end

    -- Bind session_id and table references at enqueue time
    local bound_session = session
    local bound_save_data = save_data
    local bound_session_id = session_id

    return enqueue_writer_job(function()
        local watermark = allocate_next_seq()
        bound_session.info.auto_save_watermark = watermark
        if bound_save_data and bound_save_data.sessions then
            bound_save_data.sessions[bound_session_id] = bound_session.info
        end
        -- Capture exact append array lengths at the moment SaveSystem.auto_save() serializes bound_session
        local saved_cursors = {}
        for name, tbl in pairs(bound_session.datasources or {}) do
            if type(tbl) == "table" and get_datasource_mode(name) == "append_array" then
                saved_cursors[name] = #tbl
            end
        end
        local p_session = save_manager.save(bound_session_id, bound_session)
        local p_index = save_manager.save("save_data", bound_save_data)
        return PDI.promise.all(p_session, p_index):next(function()
            return {
                saved = true,
                session_id = bound_session_id,
                watermark = watermark,
                saved_cursors = saved_cursors,
            }
        end)
    end)
end

--Retire checkpoints for a session through the serialized writer (never races in-flight writes)--
save_manager.retire_auto_save_cache = function(expected_session_id, saved_cursors)
    local session = PDI.data.session_data
    local sid = expected_session_id or (session and session.info and session.info.session_id)
    if not sid or sid == "local" then
        return resolved_promise(false)
    end

    auto_save_data = nil
    auto_save_generation = auto_save_generation + 1

    return enqueue_writer_job(function()
        local target_slot = inactive_slot()
        local seq = allocate_next_seq()
        local manifest = {
            version = AUTO_SAVE_VERSION,
            session_id = sid,
            commit_seq = seq,
            retired = true,
            snapshot_slot = target_slot,
            snapshot_sources = {},
            empty_snapshot_sources = {},
            checkpoints = {},
        }
        return save_manager.save(MANIFEST_SLOTS[target_slot], manifest):next(function()
            active_slot = target_slot
            if active_session_id == sid or active_session_id == nil then
                committed_checkpoints = {}
                next_checkpoint_id = 1
                last_auto_save_time = nil
                local current_session = PDI.data.session_data
                if current_session and current_session.info and current_session.info.session_id == sid then
                    last_saved_index = {}
                    for name, tbl in pairs(current_session.datasources or {}) do
                        if type(tbl) == "table" and get_datasource_mode(name) == "append_array" then
                            if saved_cursors and saved_cursors[name] ~= nil then
                                last_saved_index[name] = saved_cursors[name]
                            else
                                last_saved_index[name] = #tbl
                            end
                        end
                    end
                end
            end
            return true
        end)
    end)
end

--Backwards-compatible alias--
save_manager.clear_auto_save_cache = function(expected_session_id, saved_cursors)
    return save_manager.retire_auto_save_cache(expected_session_id, saved_cursors)
end

local function safe_load(filename)
    return save_manager.load(filename):next(
        function(data)
            return data
        end,
        function()
            return nil
        end
    )
end

local function is_valid_manifest(data, expected_session_id)
    if type(data) ~= "table" then
        return false
    end
    if data.version ~= AUTO_SAVE_VERSION then
        return false
    end
    if data.session_id ~= expected_session_id then
        return false
    end
    if type(data.commit_seq) ~= "number" or data.commit_seq < 1 then
        return false
    end
    if type(data.retired) ~= "boolean" then
        return false
    end
    if type(data.checkpoints) ~= "table" then
        return false
    end
    if not data.retired then
        if data.snapshot_slot ~= "a" and data.snapshot_slot ~= "b" then
            return false
        end
        if type(data.snapshot_sources) ~= "table" then
            return false
        end
        for i = 1, #data.snapshot_sources do
            if type(data.snapshot_sources[i]) ~= "string" then
                return false
            end
        end
        if data.empty_snapshot_sources ~= nil then
            if type(data.empty_snapshot_sources) ~= "table" then
                return false
            end
            for i = 1, #data.empty_snapshot_sources do
                if type(data.empty_snapshot_sources[i]) ~= "string" then
                    return false
                end
            end
        end
    end
    return true
end

local function try_recover_candidate(candidate, expected_session_id)
    local manifest = candidate.manifest
    local temp_arrays = {}
    local temp_snapshots = {}

    -- Build flat list of (checkpoint_entry, part_index) so we decode 1 part at a time
    local part_refs = {}
    local max_checkpoint_id = 0
    for i = 1, #manifest.checkpoints do
        local entry = manifest.checkpoints[i]
        if type(entry) ~= "table"
            or type(entry.id) ~= "number"
            or type(entry.parts) ~= "number"
            or type(entry.commit_seq) ~= "number"
            or entry.parts < 1 then
            return resolved_promise(nil)
        end
        if entry.id > max_checkpoint_id then
            max_checkpoint_id = entry.id
        end
        for p = 1, entry.parts do
            part_refs[#part_refs + 1] = {
                entry = entry,
                part_index = p,
            }
        end
    end

    local valid = true

    -- 1. Sequentially load, validate, and stream-apply append parts (1 decoded part live at a time)
    return run_sequential_promises(part_refs, function(ref)
        local entry = ref.entry
        local p = ref.part_index
        return safe_load(part_filename(entry.id, p)):next(function(part)
            if type(part) ~= "table"
                or part.version ~= AUTO_SAVE_VERSION
                or part.session_id ~= expected_session_id
                or part.commit_seq ~= entry.commit_seq
                or part.checkpoint_id ~= entry.id
                or part.part_index ~= p
                or part.part_count ~= entry.parts
                or type(part.ops) ~= "table" then
                valid = false
                return false
            end

            for oi = 1, #part.ops do
                local op = part.ops[oi]
                if type(op) ~= "table" or type(op.source) ~= "string" then
                    valid = false
                    return false
                end
                local target = temp_arrays[op.source]
                if not target then
                    target = { replaced = false, rows = {} }
                    temp_arrays[op.source] = target
                end
                if op.op == "replace" then
                    if type(op.rows) ~= "table" then
                        valid = false
                        return false
                    end
                    target.replaced = true
                    target.rows = {}
                    for r = 1, #op.rows do
                        target.rows[r] = op.rows[r]
                    end
                elseif op.op == "append" then
                    if type(op.start_index) ~= "number" or type(op.rows) ~= "table" then
                        valid = false
                        return false
                    end
                    for r = 1, #op.rows do
                        target.rows[op.start_index + r - 1] = op.rows[r]
                    end
                else
                    valid = false
                    return false
                end
            end

            return true
        end)
    end):next(function()
        if not valid then
            return nil
        end
        -- 2. Sequentially load and validate snapshots from manifest.snapshot_slot
        return run_sequential_promises(manifest.snapshot_sources, function(source_name, idx)
            return safe_load(snapshot_filename(manifest.snapshot_slot, idx)):next(function(snap)
                if type(snap) ~= "table"
                    or snap.version ~= AUTO_SAVE_VERSION
                    or snap.session_id ~= expected_session_id
                    or snap.commit_seq ~= manifest.commit_seq
                    or snap.source ~= source_name
                    or type(snap.rows) ~= "table" then
                    valid = false
                    return false
                end
                temp_snapshots[source_name] = snap.rows
                return true
            end)
        end):next(function()
            if not valid then
                return nil
            end
            -- Apply explicit empty snapshot replacements recorded in the manifest
            if type(manifest.empty_snapshot_sources) == "table" then
                for i = 1, #manifest.empty_snapshot_sources do
                    local empty_name = manifest.empty_snapshot_sources[i]
                    if type(empty_name) == "string" then
                        temp_snapshots[empty_name] = {}
                    end
                end
            end
            return {
                slot = candidate.slot,
                manifest = manifest,
                arrays = temp_arrays,
                snapshots = temp_snapshots,
                next_checkpoint_id = max_checkpoint_id + 1,
            }
        end)
    end)
end

--Load and validate A/B manifests + parts for the loaded session on startup--
local function load_auto_save(loaded_session)
    PDI.debug("load_auto_save", "start")
    local session_id = loaded_session and loaded_session.info and loaded_session.info.session_id
    if not session_id or session_id == "local" then
        auto_save_data = nil
        auto_save_recovery_meta = nil
        return resolved_promise(true)
    end

    local base_watermark = (loaded_session.info and loaded_session.info.auto_save_watermark) or 0

    return PDI.promise.all(
        safe_load(MANIFEST_SLOTS.a),
        safe_load(MANIFEST_SLOTS.b)
    ):next(function(results)
        local raw_a = results[1]
        local raw_b = results[2]
        local candidates = {}
        if is_valid_manifest(raw_a, session_id) then
            candidates[#candidates + 1] = { slot = "a", manifest = raw_a }
        end
        if is_valid_manifest(raw_b, session_id) then
            candidates[#candidates + 1] = { slot = "b", manifest = raw_b }
        end
        table.sort(candidates, function(x, y)
            return x.manifest.commit_seq > y.manifest.commit_seq
        end)

        local highest_seq = base_watermark
        if candidates[1] and candidates[1].manifest.commit_seq > highest_seq then
            highest_seq = candidates[1].manifest.commit_seq
        end

        local function try_index(idx)
            local candidate = candidates[idx]
            if not candidate then
                auto_save_data = nil
                auto_save_recovery_meta = {
                    session_id = session_id,
                    highest_commit_seq = highest_seq,
                    recovered_active_slot = nil,
                    checkpoints = {},
                    next_checkpoint_id = 1,
                }
                return resolved_promise(true)
            end

            local manifest = candidate.manifest
            if manifest.retired or manifest.commit_seq <= base_watermark then
                auto_save_data = nil
                auto_save_recovery_meta = {
                    session_id = session_id,
                    highest_commit_seq = highest_seq,
                    recovered_active_slot = candidate.slot,
                    checkpoints = {},
                    next_checkpoint_id = 1,
                }
                return resolved_promise(true)
            end

            return try_recover_candidate(candidate, session_id):next(function(recovered)
                if recovered then
                    auto_save_data = {
                        session_id = session_id,
                        arrays = recovered.arrays,
                        snapshots = recovered.snapshots,
                    }
                    auto_save_recovery_meta = {
                        session_id = session_id,
                        highest_commit_seq = highest_seq,
                        recovered_active_slot = recovered.slot,
                        checkpoints = copy_checkpoints(recovered.manifest.checkpoints),
                        next_checkpoint_id = recovered.next_checkpoint_id,
                    }
                    return true
                end
                mod:warning("Autosave candidate slot %s (seq %s) failed validation; trying fallback",
                    tostring(candidate.slot), tostring(manifest.commit_seq))
                return try_index(idx + 1)
            end)
        end

        return try_index(1)
    end)
end

-- The disk checkpoint is loaded at startup. Later reconnects use the live session.
save_manager.take_loaded_auto_save_data = function()
    local recovered = auto_save_data
    local meta = auto_save_recovery_meta
    auto_save_data = nil
    auto_save_recovery_meta = nil
    return recovered, meta
end

--Returns a promise that resolves once startup init + autosave recovery completes--
save_manager.when_initialized = function()
    if init_promise then
        return init_promise
    end
    return resolved_promise(true)
end

--Initialize module, loads the save data, and latest session data--
save_manager.init = function(input_table)
    PDI = input_table

    local promise = PDI.promise:new()
    init_promise = promise
    local sessions_index
    local sessions
    local session_id
    save_manager.load("save_data")
    :next(
        function(data)
            PDI.data.save_data = data
        end,
        function(err)
            PDI.data.save_data = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\templates\save_data_template]])
            return save_manager.save("save_data", PDI.data.save_data)
        end
    )
    :next(
        function()
            sessions_index = PDI.data.save_data.sessions_index
            session_id = sessions_index[#sessions_index]
            if session_id then
                return save_manager.load(session_id)
            else
                return PDI.session_manager.new()
            end
        end
    )
    :next(
        function(data)
            PDI.data.session_data = data
            PDI.session_manager.prepare_session(data)
        end,
        function(err)
            PDI.data.session_data = PDI.session_manager.new()
            sessions = PDI.data.save_data.sessions
            table.remove(sessions_index,#sessions_index)
            sessions[session_id] = nil
            session_id = nil
            return save_manager.save("save_data", PDI.data.save_data)
        end
    )
    :next(
        function()
            if session_id then
                return load_auto_save(PDI.data.session_data)
            end
        end,
        function(err)
            print("------")
            DMF:dump(err)
            print("------")
        end
    )
    :next(
        function()
            promise:resolve()
        end,
        function(err)
            print("------")
            DMF:dump(err)
            print("------")
            promise:resolve()
        end
    )
    return promise
end

--Update function--
save_manager.update = function()
    handle_queue()
    auto_save()
end

--Function to register additional filenames to be uses to save files--
save_manager.register_filename = function(table_name, file_name)
    save_manager.filenames[table_name] = file_name
end

--Test/debug inspection helper--
save_manager.get_debug_state = function()
    return {
        active_session_id = active_session_id,
        active_slot = active_slot,
        commit_seq = commit_seq,
        next_checkpoint_id = next_checkpoint_id,
        committed_checkpoints = copy_checkpoints(committed_checkpoints),
        writer_active = writer_active,
        writer_queue_len = #writer_queue,
    }
end

return save_manager
