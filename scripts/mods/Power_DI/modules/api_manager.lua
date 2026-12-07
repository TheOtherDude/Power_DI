local mod = get_mod("Power_DI")
local PDI
local api_manager = {}

--Internal functions--
api_manager.init = function(input_table)
    PDI = input_table
    mod.extension_api_version = 1

    --Utilities--
    mod.utilities = {}
    mod.utilities.get_gameplay_time = function()
        return PDI.utilities.get_gameplay_time()
    end
    mod.utilities.in_game = function()
        return PDI.utilities.in_game()
    end
    mod.utilities.has_gameplay_timer = function()
        return PDI.utilities.has_gameplay_timer()
    end
    mod.utilities.get_unit_uuid = function(input_unit)
        return PDI.utilities.get_unit_uuid(input_unit)
    end
    mod.utilities.get_address = function(input_table)
        return PDI.utilities.get_address(input_table)
    end
    mod.utilities.get_position = function(input_unit)
        return PDI.utilities.get_position(input_unit)
    end
    mod.utilities.vector_to_string = function(input_vector)
        return PDI.utilities.vector_to_string(input_vector)
    end
    mod.utilities.register_localization_mod = function(plugin_mod, opts)
        return PDI.utilities.register_localization_mod(plugin_mod, opts)
    end

    --Datasource API--
    mod.datasources = {}
    mod.datasources.get_available_datasources = function()
        return PDI.datasource_manager.get_available_datasources()
    end
    mod.datasources.register_datasource = function(datasource_template)
        return PDI.datasource_manager.register_datasource(datasource_template)
    end
    mod.datasources.get_session_datasource = function(datasource_name)
        return PDI.datasource_manager.get_session_datasource(datasource_name)
    end
    mod.datasources.get_datasource_getter = function(datasource_name)
        return PDI.datasource_manager.get_datasource_getter(datasource_name)
    end
    mod.datasources.register_extension = function(extension_template)
        return PDI.datasource_manager.register_extension(extension_template)
    end

    --Dataset API--
    mod.datasets = {}
    mod.datasets.get_available_datasets = function()
        return PDI.dataset_manager.get_available_datasets()
    end
    mod.datasets.register_dataset = function(dataset_template)
        return PDI.dataset_manager.register_dataset(dataset_template)
    end
    mod.datasets.register_extension = function(extension_template)
        return PDI.dataset_manager.register_extension(extension_template)
    end

    --Lookup tables API--
    mod.lookup_tables = {}
    mod.lookup_tables.get_available_lookup_tables = function()
        return PDI.lookup_manager.get_available_lookup_tables()
    end
    mod.lookup_tables.register_lookup_table = function(lookup_table_template)
        return PDI.lookup_manager.register_lookup_table(lookup_table_template)
    end

    --Report API--
    mod.reports = {}
    mod.reports.get_available_reports = function()
        return PDI.report_manager.get_available_reports()
    end
    mod.reports.register_report = function(report_template)
        return PDI.report_manager.register_report(report_template)
    end

    --Session lifecycle API--
    mod.sessions = {}
    mod.sessions.register_callbacks = function(callback_id, callbacks)
        return PDI.session_manager.register_callbacks(callback_id, callbacks)
    end
    mod.sessions.is_session_active = function()
        return PDI.session_manager.is_session_active()
    end
end

return api_manager