local mod = get_mod("Power_DI")
local PDI
local session_manager = {}
session_manager.sessions = {}
session_manager.registered_callbacks = {}
local session_active = false

session_manager.register_callbacks = function(callback_id, callbacks)
    if type(callback_id) ~= "string" then
        error("callback_id must be a string")
    elseif type(callbacks) ~= "table" then
        error("callbacks must be a table")
    end
    local entry = {
        id = callback_id,
        on_session_start = callbacks.on_session_start,
        on_session_resume = callbacks.on_session_resume,
        on_session_end = callbacks.on_session_end,
    }
    local replaced = false
    for i = 1, #session_manager.registered_callbacks do
        if session_manager.registered_callbacks[i].id == callback_id then
            session_manager.registered_callbacks[i] = entry
            replaced = true
            break
        end
    end
    if not replaced then
        session_manager.registered_callbacks[#session_manager.registered_callbacks + 1] = entry
    end
    table.sort(session_manager.registered_callbacks, function(a, b)
        return a.id < b.id
    end)
    return true
end

session_manager.is_session_active = function()
    return session_active
end

session_manager.notify_session_active = function(session, was_resumed)
    session_active = true
    for i = 1, #session_manager.registered_callbacks do
        local cb = session_manager.registered_callbacks[i]
        if cb.on_session_start then
            cb.on_session_start(session, was_resumed)
        end
        if was_resumed and cb.on_session_resume then
            cb.on_session_resume(session)
        end
    end
end

session_manager.notify_session_end = function(session)
    if not session_active then
        return
    end
    session_active = false
    for i = 1, #session_manager.registered_callbacks do
        local cb = session_manager.registered_callbacks[i]
        if cb.on_session_end then
            cb.on_session_end(session)
        end
    end
end

local function get_havoc_session_info()
    local difficulty_manager = Managers.state and Managers.state.difficulty
    local havoc_data = difficulty_manager and difficulty_manager.get_parsed_havoc_data and
        difficulty_manager:get_parsed_havoc_data()

    if not havoc_data or not havoc_data.havoc_rank then
        return nil
    end

    return {
        havoc_rank = havoc_data.havoc_rank,
        havoc_circumstances = table.clone(havoc_data.circumstances or {}),
    }
end

--Function to generate a session id--
local function generate_session_id()
    local session_id = Managers.connection:session_id() or "local"
    return session_id
end

--Function to prepare a session for use with datasets and reports--
session_manager.prepare_session = function(session)
    PDI.dataset_manager.prepare_session(session)
    PDI.report_manager.prepare_session(session)
end

--Initialize module--
session_manager.init = function(input_table)
    PDI = input_table
end

--Function to create a new session--
session_manager.new = function()
    local save_data = PDI.data.save_data
    local session_id = generate_session_id()
    local session_index = #save_data.sessions_index+1
    local session = {}
    local state_manager = Managers.state
    local data_service_manager = Managers.data_service
    local mechanism_manager = Managers.mechanism
    local backend_mission_id = mechanism_manager and mechanism_manager:backend_mission_id()
    session.info = {}
    session.info.session_id = session_id
    session.info.game_version = APPLICATION_SETTINGS.game_version
    session.info.power_di_version = mod.version
    local connection_manager = Managers and Managers.connection
    session.info.region = connection_manager and connection_manager.region and connection_manager:region() or nil
    session.info.mission = state_manager.mission and state_manager.mission:mission()

    if backend_mission_id then
        data_service_manager.mission_board:fetch_mission(backend_mission_id)
        :next(
            function(mission_data)
                session_manager.update_current_session_info({["mission_data"] = mission_data.mission})
                session_manager.save_all_data()
                --session.info.mission_data = mission_data.mission
                --PDI.save_manager.save("save_data", PDI.data.save_data)
            end
        )
    end

    session.info.difficulty = state_manager.difficulty and state_manager.difficulty:get_initial_challenge() or nil
    local havoc_session_info = get_havoc_session_info()
    if havoc_session_info then
        session.info.havoc_rank = havoc_session_info.havoc_rank
        session.info.havoc_circumstances = havoc_session_info.havoc_circumstances
    end
    --session.info.date = os.date("%d/%m/%Y")
    session.info.start_time = os.time()
    session.info.resumed = false

    if session_id ~= "local" then
        save_data.sessions[session_id] = session.info
        save_data.sessions_index[session_index] = session_id
    end

    PDI.datasource_manager.clear_cache()
    PDI.datasource_manager.reset_extension_breakers()
    PDI.datasource_manager.add_datasources(session)
    return session
end

--Function to save the current session data to disk, returns a promise on all paths--
session_manager.save_all_data = function ()
    local session = PDI.data.session_data
    local session_id = session and session.info and session.info.session_id
    if not session_id or session_id == "local" then
        local p = PDI.promise:new()
        p:resolve(false)
        return p
    end
    return PDI.save_manager.enqueue_full_save(session, PDI.data.save_data)
end

--Function to load a session by session_id, returns a promise--
--The engine caps the Lua heap at 2GB, so garbage from the session browser and the previously
--loaded session is collected explicitly to keep the peak during a load as low as possible.
session_manager.load_session = function(session_id)
    local promise = PDI.promise:new()
    collectgarbage("collect")
    PDI.save_manager.load(session_id)
    :next(
        function(data)
            PDI.data.session_data = data
            collectgarbage("collect")
            session_manager.prepare_session(data)
            promise:resolve(data)
        end
    )
    return promise
end

--Function to save the current session, mirror from save manager, returns a promise--
session_manager.save_session = function()
    return PDI.save_manager.save_session_data()
end

--Updates the current session info in the save data table--
session_manager.update_current_session_info = function(session_info)
    local save_data = PDI.data.save_data
    local session_data = PDI.data.session_data
    local session_id = session_data.info.session_id

    if session_id then
        for key, value in pairs(session_info) do
            session_data.info[key] = value
        end
        save_data.sessions[session_id] = session_data.info
    end    
end

--Function to decide to create a new session, or resume a old session due to a crash--
session_manager.resume_or_create_session = function()
    local last_session_id = PDI.data.session_data and PDI.data.session_data.info and PDI.data.session_data.info.session_id
    local current_session_id = generate_session_id()
    local auto_save_data, recovery_meta = PDI.save_manager.take_loaded_auto_save_data()
    local was_resumed = false
    if last_session_id == current_session_id and last_session_id ~= "local" then
        was_resumed = true
        local session = PDI.data.session_data
        PDI.datasource_manager.add_datasources(session)
        if auto_save_data and auto_save_data.session_id == current_session_id then
            for name, entry in pairs(auto_save_data.arrays or {}) do
                if entry.replaced then
                    session.datasources[name] = entry.rows
                else
                    local target = session.datasources[name] or {}
                    for index, row in pairs(entry.rows) do
                        target[index] = row
                    end
                    session.datasources[name] = target
                end
            end
            for name, snap_rows in pairs(auto_save_data.snapshots or {}) do
                session.datasources[name] = snap_rows
            end
        end
        mod.cache.active_player_states = {}
        PDI.datasource_manager.reset_extension_breakers()
        PDI.datasource_manager.prune_extension_datasources(session)
        session_manager.update_current_session_info({resumed = true})
        PDI.save_manager.seed_auto_save_state(session, recovery_meta)
    else
        PDI.data.session_data = session_manager.new()
        PDI.save_manager.begin_session(PDI.data.session_data)
    end
    session_manager.prepare_session(PDI.data.session_data)

    session_manager.save_all_data():next(
        function(result)
            if was_resumed and result and result.saved then
                return PDI.save_manager.retire_auto_save_cache(result.session_id, result.saved_cursors)
            end
        end,
        function(err)
            mod:warning("Initial/resume session save failed; preserving autosave state: %s", tostring(err))
        end
    )

    if current_session_id == "local" then
        local local_player = Managers.player:local_player(1)
        local local_player_name = local_player:name()
        local local_player_unit = local_player and local_player.player_unit
        local local_player_unit_uuid = local_player_unit and PDI.utilities.get_unit_uuid(local_player_unit)
        local player_profiles_datasource = PDI.data.session_data.datasources.PlayerProfiles
        local unit_spawner_manager_datasource = PDI.data.session_data.datasources.UnitSpawnerManager
        local local_player_profile = PDI.utilities.copy(local_player._profile)
        PDI.utilities.clean_table_for_saving(local_player_profile)
        player_profiles_datasource[local_player_unit_uuid] = local_player_profile

        local temp_table = {}

        temp_table.unit_template_name = "player_character"
        temp_table.unit_name = local_player_name
        temp_table.time = 0

        unit_spawner_manager_datasource[local_player_unit_uuid] = temp_table
    end
    return was_resumed
end

--Get the currently loaded session id--
session_manager.get_loaded_session_id = function()
    local session_id = PDI.data.session_data.info and PDI.data.session_data.info.session_id
    return session_id
end

return session_manager

