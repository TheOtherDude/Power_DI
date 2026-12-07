local mod = get_mod("Power_DI")
local PDI
local dataset_manager = {}

dataset_manager.registered_datasets = {}
dataset_manager.registered_extensions = {}
local function_set, must_yield, is_array

local RESERVED_FIELDS = {
    original_index = true,
    source_index = true,
}

local LUA_KEYWORDS = {
    ["and"] = true, ["break"] = true, ["do"] = true, ["else"] = true,
    ["elseif"] = true, ["end"] = true, ["false"] = true, ["for"] = true,
    ["function"] = true, ["goto"] = true, ["if"] = true, ["in"] = true,
    ["local"] = true, ["nil"] = true, ["not"] = true, ["or"] = true,
    ["repeat"] = true, ["return"] = true, ["then"] = true, ["true"] = true,
    ["until"] = true, ["while"] = true,
}

local ALLOWED_LEGEND_TYPES = {
    string = true,
    number = true,
    boolean = true,
    player = true,
}

local function is_valid_identifier(name)
    return type(name) == "string"
        and string.match(name, "^[%a_][%w_]*$") ~= nil
        and not LUA_KEYWORDS[name]
end

local function rejected_promise(err)
    local p = PDI.promise:new()
    p:reject(err)
    return p
end

local function extension_joins_field(ext, field_name)
    if not ext or not ext.join or not ext.join.fields then
        return false
    end
    for i = 1, #ext.join.fields do
        if ext.join.fields[i] == field_name then
            return true
        end
    end
    return false
end

local function compute_base_dataset_hash(dataset_template)
    local prev_fn = dataset_template.dataset_function
    local prev_hash = dataset_template.hash
    dataset_template.dataset_function = string.dump(prev_fn)
    dataset_template.hash = nil
    local hash = PDI.utilities.hash(dataset_template)
    dataset_template.dataset_function = prev_fn
    dataset_template.hash = prev_hash
    return hash
end

--Wrap a function with a the coroutine yield check--
local function coroutine_wrapper(self,fn)
    local coroutine_function = function(...)
        if must_yield(self) then
            coroutine:yield()
        end
        return fn(...)
    end
    return coroutine_function
end
--Coroutine to clone a datasource to a dataset--
local function clone_datasource_coroutine (self, datasource_name)
    PDI.debug("clone_datasource_coroutine","start")
    local session = self._session
    local datasources = session and session.datasources
    if self.datasource_proxies[datasource_name] and datasources then
        self.dataset = PDI.utilities.safe_clone(datasources[datasource_name], true)
        PDI.debug("clone_datasource_coroutine","end")
    end
end

--Coroutine to apply ordered O(N+M) sparse extension joins matching parent_datasource_name--
local function apply_extension_joins_coroutine(self, parent_datasource_name)
    PDI.debug("apply_extension_joins_coroutine", "start")
    local resolved = self._resolved_template
    local joins = resolved and resolved.joins
    if not joins or #joins == 0 or not is_array(self.dataset) then
        PDI.debug("apply_extension_joins_coroutine", "end")
        return
    end
    local session = self._session
    local session_datasources = session and session.datasources
    if type(session_datasources) ~= "table" then
        PDI.debug("apply_extension_joins_coroutine", "end")
        return
    end

    local dataset = self.dataset
    local dataset_len = #dataset

    for ji = 1, #joins do
        local join_spec = joins[ji]
        if join_spec.parent == parent_datasource_name then
            local comp = session_datasources[join_spec.source]
            if type(comp) == "table" and #comp > 0 then
                local comp_idx = 1
                local comp_len = #comp
                local fields = join_spec.fields
                local override_fields = join_spec.override_fields
                local joined_fields = self.joined_fields

                for row_idx = 1, dataset_len do
                    if must_yield(self) then
                        coroutine.yield()
                    end
                    local row = dataset[row_idx]
                    if type(row) == "table" then
                        local orig_idx = row.original_index or row_idx
                        while comp_idx <= comp_len do
                            local comp_row = comp[comp_idx]
                            local src_idx = type(comp_row) == "table" and comp_row.source_index or nil
                            if type(src_idx) == "number" and src_idx >= orig_idx then
                                break
                            end
                            comp_idx = comp_idx + 1
                        end
                        if comp_idx <= comp_len then
                            local comp_row = comp[comp_idx]
                            if type(comp_row) == "table" and comp_row.source_index == orig_idx then
                                local joined_any = false
                                for fi = 1, #fields do
                                    local field_name = fields[fi]
                                    local val = comp_row[field_name]
                                    if val ~= nil then
                                        if row[field_name] ~= nil and not (override_fields and override_fields[field_name]) then
                                            error("Extension join from \""..join_spec.source.."\" attempted to overwrite existing parent field \""..field_name.."\" without declaring it in overrides")
                                        end
                                        row[field_name] = type(val) == "table" and PDI.utilities.safe_clone(val) or val
                                        if joined_fields then
                                            joined_fields[field_name] = true
                                        end
                                        joined_any = true
                                    end
                                end
                                if joined_any and self._metrics then
                                    self._metrics.joined_rows = self._metrics.joined_rows + 1
                                end
                                comp_idx = comp_idx + 1
                            end
                        end
                    end
                end
            end
        end
    end
    PDI.debug("apply_extension_joins_coroutine", "end")
end

--Coroutine to strip fields not present in the resolved legend before caching--
local function prune_to_legend_coroutine(self, legend)
    PDI.debug("prune_to_legend_coroutine", "start")
    if type(self.dataset) == "table" and type(legend) == "table" then
        for _, row in ipairs(self.dataset) do
            if must_yield(self) then
                coroutine.yield()
            end
            if type(row) == "table" then
                for k in pairs(row) do
                    if legend[k] == nil then
                        row[k] = nil
                    end
                end
            end
        end
    end
    PDI.debug("prune_to_legend_coroutine", "end")
end

--Coroutine to append a dataset with an other datasource--
local function append_datasource_coroutine (self, datasource_name)
    PDI.debug("append_datasource_coroutine", "start")
    local session = self._session
    local datasources = session and session.datasources
    if self.datasource_proxies[datasource_name] and datasources then
        local input_table = self.dataset
        local datasource = datasources[datasource_name]
        if type(input_table) == "table" and type(datasource) == "table" then
            if (is_array(input_table) or next(input_table) == nil) and is_array(datasource) then
                PDI.debug("append_datasource_coroutine", "array")
                local original_size = #input_table
                for k, v in ipairs(input_table) do
                    if must_yield(self) then
                        coroutine.yield()
                    end
                    if type(v) == "table" and v.original_index == nil then
                        v.original_index = k
                    end
                end
                for k, v in ipairs(datasource) do
                    if must_yield(self) then
                        coroutine.yield()
                    end
                    local cloned = PDI.utilities.safe_clone(v)
                    if type(cloned) == "table" then
                        cloned.original_index = k
                    end
                    input_table[original_size+k] = cloned
                end
                PDI.debug("append_datasource_coroutine", "end")
            else
                PDI.debug("append_datasource_coroutine", "table")
                for k, v in pairs(datasource) do
                    if must_yield(self) then
                        coroutine.yield()
                    end
                    input_table[k] = PDI.utilities.safe_clone(v)
                end
                PDI.debug("append_datasource_coroutine", "end")
            end
        end
    end
end

--Coroutine to iterate over a dataset--
local function iterate_dataset_coroutine(self, calculation_function)
    PDI.debug("iterate_dataset_coroutine", "start")
    local calculation_function = coroutine_wrapper(self,calculation_function)
    if is_array(self.dataset) then
        PDI.debug("iterate_dataset_coroutine", "array")
        for k, v in ipairs(self.dataset) do
            calculation_function(k,v)
        end
    else
        PDI.debug("iterate_dataset_coroutine", "table")
        for k, v in pairs(self.dataset) do
            calculation_function(k,v)
        end
    end
    PDI.debug("iterate_dataset_coroutine", "end")
end

--Coroutine to iterate over a datasource--
local function iterate_datasource_coroutine(self, datasource, calculation_function)
    PDI.debug("iterate_datasource_coroutine", "start")
    local calculation_function = coroutine_wrapper(self,calculation_function)
    if is_array(datasource) then
        PDI.debug("iterate_datasource_coroutine", "array")
        for k, v in ipairs(datasource) do
            if type(v) == "table" then
                v = PDI.utilities.safe_clone(v)
            end
            calculation_function(k,v)
        end
    else
        PDI.debug("iterate_datasource_coroutine", "table")
        for k, v in pairs(datasource) do
            if type(v) == "table" then
                v = PDI.utilities.safe_clone(v)
            end
            calculation_function(k,v)
        end
    end
    PDI.debug("iterate_datasource_coroutine", "end")
end

--Coroutine to iterate over a lookup table--
-- local function iterate_lookup_coroutine(self, lookup, calculation_function)
--     PDI.debug("iterate_lookup_coroutine", "start")
--     local calculation_function = coroutine_wrapper(self,calculation_function)
--     if is_array(lookup) then
--         PDI.debug("iterate_lookup_coroutine", "array")
--         for k, v in ipairs(lookup) do
--             if type(v) == "table" then
--                 v = table.clone(v)
--             end
--             calculation_function(k,v)
--         end
--     else
--         PDI.debug("iterate_lookup_coroutine", "table")
--         for k, v in pairs(lookup) do
--             if type(v) == "table" then
--                 v = table.clone(v)
--             end
--             calculation_function(k,v)
--         end
--     end
--     PDI.debug("iterate_lookup_coroutine", "end")
-- end

--Coroutine to sort a dataset--
local function sort_dataset_coroutine (self, sort_function)
    local function set2( t , i , j , ival , jval )
        t[ i ] = ival ; -- lua_rawseti(L, 1, i);
        t[ j ] = jval ; -- lua_rawseti(L, 1, j);
     end
     local function default_comp( a , b )
        return a < b
     end
    local function auxsort( t , l , u , sort_comp )
 
        while l < u do 
            if PDI.coroutine_manager.must_yield(self) then
                coroutine:yield()
            end
           -- sort elements a[l], a[(l+u)/2] and a[u]
     
           do
              local a = t[ l ] -- lua_rawgeti(L, 1, l);
              local b = t[ u ] -- lua_rawgeti(L, 1, u);
     
              if sort_comp( b , a ) then
                 set2( t , l , u , b , a ) -- /* swap a[l] - a[u] */
              end
           end
     
           if u - l == 1 then break end -- only 2 elements
     
           local i = math.floor( ( l + u ) / 2 ) ; -- -- for tail recursion (i).
     
           do
              local a = t[ i ] -- lua_rawgeti(L, 1, i);
              local b = t[ l ] -- lua_rawgeti(L, 1, l);
     
              if sort_comp( a , b ) then -- a[i] < a[l] ?
                 set2( t , i , l , b , a )
              else
                 b = nil -- remove a[l]
                 b = t[ u ]
                 if sort_comp( b , a ) then -- a[u]<a[i] ?
                    set2( t , i , u , b , a )
                 end
              end
           end
     
           if u - l == 2 then break end ; -- only 3 elements
     
           local P = t[ i ] -- Pivot.
           local P2 = P -- lua_pushvalue(L, -1);
           local b = t[ u - 1 ]
     
           set2( t , i , u - 1 , b , P2 )
           -- a[l] <= P == a[u-1] <= a[u], only need to sort from l+1 to u-2 */
     
           i = l ;
     
           local j = u - 1 ; -- for tail recursion (j).
     
           while true do -- for( ; ; )
              -- invariant: a[l..i] <= P <= a[j..u]
              -- repeat ++i until a[i] >= P
     
              i = i + 1 ; -- ++i
              local a = t[ i ] -- lua_rawgeti(L, 1, i)
     
              while sort_comp( a , P ) do
                 i = i + 1 ; -- ++i
                 a = t[ i ] -- lua_rawgeti(L, 1, i)
              end
     
              -- repeat --j until a[j] <= P
     
              j = j - 1 ; -- --j
              local b = t[ j ]
     
              while sort_comp( P , b ) do
                 j = j - 1 ; -- --j
                 b = t[ j ] -- lua_rawgeti(L, 1, j)
              end
     
              if j < i then
                 break
              end
     
              set2( t , i , j , b , a )
           end -- End for.
     
           t[ u - 1 ] , t[ i ] = t[ i ] , t[ u - 1 ] ;
     
           -- a[l..i-1] <= a[i] == P <= a[i+1..u] */
           -- adjust so that smaller half is in [j..i] and larger one in [l..u] */
     
           if ( i - l ) < ( u - i ) then
              j = l ;
              i = i - 1 ;
              l = i + 2 ;
           else
              j = i + 1 ;
              i = u ;
              u = j - 2 ;
           end
     
           auxsort( t , j , i , sort_comp ) ;  -- call recursively the smaller one */
     
        end
        -- end of while
        -- repeat the routine for the larger one
     
     end
    PDI.debug("sort_dataset_coroutine", "start")
    assert(type(self.dataset) == "table")
    if sort_function then
       assert(type(sort_function) == "function")
    end
 
    auxsort(self.dataset, 1, #self.dataset, sort_function or default_comp)
    PDI.debug("sort_dataset_coroutine", "end")
end

--Generate the proxy tables which will be available to the dataset creation functions--
local function generate_proxies(session)
    local proxies = {}
    proxies.datasource_proxies = {}
    proxies.lookup_proxies = {}
    local datasources = session.datasources
    local lookup_tables = PDI.lookup_manager.get_lookup_tables()
   
    for datasource_name, datasource_table in pairs(datasources) do
        proxies.datasource_proxies[datasource_name] = PDI.utilities.create_proxy_table(datasource_table)
    end
    for lookup_table, lookup_data in pairs(lookup_tables) do
        proxies.lookup_proxies[lookup_table] = PDI.utilities.create_proxy_table(lookup_data)
    end
    return proxies
end

--Generate the shared data table for one resolved dataset template--
local function build_shared_data_for_dataset(resolved, session, proxies)
    local shared_data_dataset = {}
    shared_data_dataset.name = resolved.name
    shared_data_dataset.dataset = {}
    shared_data_dataset.datasource_proxies = {}
    shared_data_dataset.lookup_proxies = proxies.lookup_proxies
    shared_data_dataset.session_info = PDI.utilities.create_proxy_table(session.info)
    shared_data_dataset._resolved_template = resolved
    for _, datasource_name in ipairs(resolved.required_datasources or {}) do
        shared_data_dataset.datasource_proxies[datasource_name] = proxies.datasource_proxies[datasource_name]
    end
    for _, datasource_name in ipairs(resolved.optional_datasources or {}) do
        if proxies.datasource_proxies[datasource_name] then
            shared_data_dataset.datasource_proxies[datasource_name] = proxies.datasource_proxies[datasource_name]
        end
    end
    for function_name, fn in pairs(function_set) do
        shared_data_dataset[function_name] = fn
    end
    return shared_data_dataset
end

--Initialize module--
dataset_manager.init = function (input_table)
    PDI = input_table
    must_yield = PDI.coroutine_manager.must_yield
    is_array = PDI.utilities.is_array
    local dataset_templates = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\templates\dataset_templates]])
    for dataset_name, dataset_template in pairs(dataset_templates) do
        mod.datasets.register_dataset(dataset_template)
    end
end

--Update function, currently not needed--
dataset_manager.update = function()

end

--Function to register a dataset, accessible via the API--
dataset_manager.register_dataset = function(dataset_template)
    local dataset_name = dataset_template.name
    if not dataset_name or type(dataset_name) ~= "string" then
        error("data source name must be a string")
    elseif not dataset_template or type(dataset_template) ~= "table" then
        error("required dataset template not supplied")
    elseif dataset_manager.registered_datasets[dataset_name] then
        error("dataset with the name \""..dataset_name.."\" already exists")
    else
        for _,v in pairs(dataset_template.required_datasources) do
            if not PDI.datasource_manager.registered_datasources[v] then
                error("data source with the name \""..v.."\" not found")
            end
        end

        dataset_template.hash = compute_base_dataset_hash(dataset_template)
        dataset_manager.registered_datasets[dataset_name] = dataset_template
        if PDI.data and PDI.data.session_data then
            dataset_manager.prepare_session(PDI.data.session_data)
        end
        return true
    end
end

--Register a composable dataset extension without mutating the base dataset template--
dataset_manager.register_extension = function(ext)
    if type(ext) ~= "table" then
        error("Dataset extension must be a table")
    end
    local ext_name = ext.name
    local extends = ext.extends
    if type(ext_name) ~= "string" or ext_name == "" then
        error("Dataset extension is missing a valid name")
    elseif type(extends) ~= "string" or not dataset_manager.registered_datasets[extends] then
        error("Dataset \""..tostring(extends).."\" not found")
    elseif ext.revision ~= nil and type(ext.revision) ~= "number" then
        error("Dataset extension \""..ext_name.."\" revision must be a number")
    elseif ext.prepare ~= nil and type(ext.prepare) ~= "function" then
        error("Dataset extension \""..ext_name.."\" prepare must be a function")
    elseif ext.finalize ~= nil and type(ext.finalize) ~= "function" then
        error("Dataset extension \""..ext_name.."\" finalize must be a function")
    end

    local base_template = dataset_manager.registered_datasets[extends]
    local existing_exts = dataset_manager.registered_extensions[extends] or {}
    local overrides_set = {}
    if ext.overrides ~= nil then
        if type(ext.overrides) ~= "table" then
            error("Dataset extension \""..ext_name.."\" overrides must be an array")
        end
        for i = 1, #ext.overrides do
            local field = ext.overrides[i]
            if not is_valid_identifier(field) then
                error("Dataset extension \""..ext_name.."\" override field \""..tostring(field).."\" is not a valid Lua identifier")
            elseif RESERVED_FIELDS[field] then
                error("Dataset extension \""..ext_name.."\" cannot override reserved framework field \""..field.."\"")
            end
            overrides_set[field] = true
        end
    end

    local validated_join = nil
    local join_fields_set = {}
    if ext.join ~= nil then
        if type(ext.join) ~= "table"
            or type(ext.join.parent) ~= "string" or ext.join.parent == ""
            or type(ext.join.source) ~= "string" or ext.join.source == ""
            or type(ext.join.fields) ~= "table" then
            error("Dataset extension \""..ext_name.."\" join must specify parent (string), source (string), and fields (array)")
        end
        local fields_copy = {}
        for i = 1, #ext.join.fields do
            local f = ext.join.fields[i]
            if not is_valid_identifier(f) then
                error("Dataset extension \""..ext_name.."\" join field \""..tostring(f).."\" is not a valid Lua identifier")
            elseif RESERVED_FIELDS[f] then
                error("Dataset extension \""..ext_name.."\" cannot join reserved framework field \""..f.."\"")
            end
            if base_template.legend and base_template.legend[f] ~= nil and not overrides_set[f] then
                error("Dataset extension \""..ext_name.."\" join field \""..f.."\" collides with core field (declare in overrides to replace)")
            end
            for oi = 1, #existing_exts do
                local other = existing_exts[oi]
                if other.name ~= ext_name then
                    local same_source = other.join
                        and other.join.parent == ext.join.parent
                        and other.join.source == ext.join.source
                    if extension_joins_field(other, f) then
                        if not same_source and not overrides_set[f] then
                            error("Dataset extension \""..ext_name.."\" join field \""..f.."\" from \""..ext.join.source.."\" conflicts with extension \""..other.name.."\" (source \""..other.join.source.."\")")
                        end
                    elseif other.legend and other.legend[f] ~= nil and not overrides_set[f] then
                        error("Dataset extension \""..ext_name.."\" join field \""..f.."\" collides with extension \""..other.name.."\" legend field (declare in overrides to replace)")
                    end
                end
            end
            fields_copy[i] = f
            join_fields_set[f] = true
        end
        validated_join = {
            parent = ext.join.parent,
            source = ext.join.source,
            fields = fields_copy,
        }
    end

    local validated_optional = nil
    if ext.optional_datasources ~= nil then
        if type(ext.optional_datasources) ~= "table" then
            error("Dataset extension \""..ext_name.."\" optional_datasources must be an array")
        end
        validated_optional = {}
        for i = 1, #ext.optional_datasources do
            local ds = ext.optional_datasources[i]
            if type(ds) ~= "string" or ds == "" then
                error("Dataset extension \""..ext_name.."\" optional_datasources entries must be strings")
            end
            validated_optional[i] = ds
        end
    end

    local validated_legend = nil
    if ext.legend ~= nil then
        if type(ext.legend) ~= "table" then
            error("Dataset extension \""..ext_name.."\" legend must be a table")
        end
        validated_legend = {}
        for field_name, field_type in pairs(ext.legend) do
            if not is_valid_identifier(field_name) then
                error("Dataset extension \""..ext_name.."\" legend key \""..tostring(field_name).."\" must be a bare Lua identifier")
            elseif RESERVED_FIELDS[field_name] then
                error("Dataset extension \""..ext_name.."\" cannot declare reserved framework field \""..field_name.."\" in legend")
            end
            if type(field_type) ~= "string" or not ALLOWED_LEGEND_TYPES[field_type] then
                error("Dataset extension \""..ext_name.."\" legend type \""..tostring(field_type).."\" for \""..field_name.."\" is unsupported (expected string, number, boolean, or player)")
            end
            if base_template.legend and base_template.legend[field_name] ~= nil and not overrides_set[field_name] then
                error("Dataset extension \""..ext_name.."\" collides with core field \""..field_name.."\" (declare in overrides to replace)")
            end
            for i = 1, #existing_exts do
                local other = existing_exts[i]
                if other.name ~= ext_name then
                    if other.legend and other.legend[field_name] ~= nil and not overrides_set[field_name] then
                        error("Dataset extension \""..ext_name.."\" collides with extension \""..other.name.."\" on field \""..field_name.."\" (declare in overrides to replace)")
                    end
                    if extension_joins_field(other, field_name) and not overrides_set[field_name] then
                        local same_join = validated_join
                            and join_fields_set[field_name]
                            and validated_join.parent == other.join.parent
                            and validated_join.source == other.join.source
                        if not same_join then
                            error("Dataset extension \""..ext_name.."\" legend field \""..field_name.."\" collides with joined field from extension \""..other.name.."\" (declare in overrides to replace)")
                        end
                    end
                end
            end
            validated_legend[field_name] = field_type
        end
    end

    local entry = {
        name = ext_name,
        extends = extends,
        revision = ext.revision or 0,
        join = validated_join,
        optional_datasources = validated_optional,
        legend = validated_legend,
        overrides = ext.overrides and PDI.utilities.safe_clone(ext.overrides) or nil,
        prepare = ext.prepare,
        finalize = ext.finalize,
        prepare_hash = ext.prepare and PDI.utilities.hash(string.dump(ext.prepare)) or nil,
        finalize_hash = ext.finalize and PDI.utilities.hash(string.dump(ext.finalize)) or nil,
    }

    local list = dataset_manager.registered_extensions[extends]
    if not list then
        list = {}
        dataset_manager.registered_extensions[extends] = list
    end
    local replaced = false
    for i = 1, #list do
        if list[i].name == ext_name then
            list[i] = entry
            replaced = true
            break
        end
    end
    if not replaced then
        list[#list + 1] = entry
    end

    if PDI.data and PDI.data.session_data then
        dataset_manager.prepare_session(PDI.data.session_data)
    end
    return true
end

--Resolve effective dataset template for (dataset_name, session) without mutating registered_datasets--
dataset_manager.resolve_dataset = function(dataset_name, session)
    local base = dataset_manager.registered_datasets[dataset_name]
    if not base then
        return nil
    end

    session = session or (PDI.data and PDI.data.session_data)
    local session_datasources = session and session.datasources or nil
    local exts = dataset_manager.registered_extensions[dataset_name]

    local required_copy = {}
    for i = 1, #(base.required_datasources or {}) do
        required_copy[i] = base.required_datasources[i]
    end

    local legend_copy = {}
    for k, v in pairs(base.legend or {}) do
        legend_copy[k] = v
    end

    local optional_list = {}
    local optional_seen = {}
    local joins = {}
    local join_by_source = {}
    local prepares = {}
    local finalizes = {}
    local ext_signatures = nil
    local presence = nil

    if exts and #exts > 0 then
        ext_signatures = {}
        presence = {}
        for i = 1, #exts do
            local ext = exts[i]
            if ext.legend then
                for field_name, field_type in pairs(ext.legend) do
                    legend_copy[field_name] = field_type
                end
            end
            if ext.optional_datasources then
                for j = 1, #ext.optional_datasources do
                    local ds_name = ext.optional_datasources[j]
                    if not optional_seen[ds_name] then
                        optional_seen[ds_name] = true
                        optional_list[#optional_list + 1] = ds_name
                    end
                    local tbl = session_datasources and session_datasources[ds_name]
                    presence["opt:"..ds_name] = (type(tbl) == "table" and next(tbl) ~= nil) and true or false
                end
            end
            if ext.join then
                local parent = ext.join.parent
                local src = ext.join.source
                local join_key = parent.."\0"..src
                local spec = join_by_source[join_key]
                if not spec then
                    spec = { parent = parent, source = src, fields = {}, override_fields = {}, _field_seen = {} }
                    join_by_source[join_key] = spec
                    joins[#joins + 1] = spec
                end
                local ext_overrides = nil
                if ext.overrides then
                    ext_overrides = {}
                    for oi = 1, #ext.overrides do
                        ext_overrides[ext.overrides[oi]] = true
                    end
                end
                for j = 1, #ext.join.fields do
                    local f = ext.join.fields[j]
                    if not spec._field_seen[f] then
                        spec._field_seen[f] = true
                        spec.fields[#spec.fields + 1] = f
                    end
                    if ext_overrides and ext_overrides[f] then
                        spec.override_fields[f] = true
                    end
                end
                local comp_tbl = session_datasources and session_datasources[src]
                presence["join:"..parent..":"..src] = (type(comp_tbl) == "table" and #comp_tbl > 0) and true or false
            end
            if ext.prepare then
                prepares[#prepares + 1] = { name = ext.name, fn = ext.prepare }
            end
            if ext.finalize then
                finalizes[#finalizes + 1] = { name = ext.name, fn = ext.finalize }
            end
            ext_signatures[#ext_signatures + 1] = {
                name = ext.name,
                revision = ext.revision,
                prepare = ext.prepare_hash,
                finalize = ext.finalize_hash,
                legend = ext.legend,
                join = ext.join,
                optional_datasources = ext.optional_datasources,
            }
        end
        for i = 1, #joins do
            joins[i]._field_seen = nil
        end
    end

    local effective_hash = base.hash
    if ext_signatures then
        effective_hash = PDI.utilities.hash({
            base = base.hash,
            extensions = ext_signatures,
            legend = legend_copy,
            presence = presence,
        })
    end

    return {
        name = base.name,
        dataset_function = base.dataset_function,
        prune_to_legend = base.prune_to_legend,
        required_datasources = required_copy,
        optional_datasources = optional_list,
        legend = legend_copy,
        joins = joins,
        prepares = prepares,
        finalizes = finalizes,
        hash = effective_hash,
    }
end

--Function to get a list of the available datasets, accessible via the API--
dataset_manager.get_available_datasets = function()
    local output = {}
    local registered_datasets = dataset_manager.registered_datasets
    for dataset_name, _ in pairs(registered_datasets) do
        output[#output+1] = dataset_name
    end
    table.sort(output)
    return output
end

--Function to prepare the session data table for datasets--
dataset_manager.prepare_session = function (session)
    session.dataset_template_hash_lookup = session.dataset_template_hash_lookup or {}
    session.datasets = session.datasets or {}
    for dataset_name, dataset_template in pairs(dataset_manager.registered_datasets) do
        session.datasets[dataset_name] = session.datasets[dataset_name] or {}
    end
end

--Returns a resolved dataset template by name (or nil if unavailable)--
dataset_manager.get_dataset_template = function(dataset_name, session)
    local resolved = dataset_manager.resolve_dataset(dataset_name, session)
    if not resolved then
        return nil
    end
    return PDI.utilities.safe_clone(resolved)
end

dataset_manager.check_dataset_template_hash = function(dataset_template, session)
    if not dataset_template then
        return false
    end
    session = session or (PDI.data and PDI.data.session_data)
    local dataset_name = dataset_template.name
    local dataset_template_hash = dataset_template.hash
    local dataset_hash_lookup = session and session.dataset_template_hash_lookup
    local dataset_hash = dataset_hash_lookup and dataset_hash_lookup[dataset_name]
    return dataset_hash and dataset_template_hash == dataset_hash
end

--Generate a dataset, uses coroutines--
dataset_manager.generate_dataset = function(template, force, session)
    PDI.debug("generate_dataset","start")
    local dataset_name = template and template.name
    session = session or (PDI.data and PDI.data.session_data)
    local resolved = dataset_name and dataset_manager.resolve_dataset(dataset_name, session)
    if not resolved then
        return rejected_promise("Dataset \""..tostring(dataset_name).."\" is not available")
    end

    local hash_check
    if force then
        hash_check = false
    else
        hash_check = dataset_manager.check_dataset_template_hash(resolved, session)
    end

    if hash_check then
        local dataset = session and session.datasets and session.datasets[dataset_name]
        return PDI.promise.resolved({dataset, true, resolved.hash})
    else
        local promise = PDI.promise:new()
        local proxies = generate_proxies(session)
        local sd = build_shared_data_for_dataset(resolved, session, proxies)
        sd._session = session
        sd._force = force and true or false
        sd._initial_source_appended = false
        sd._extensions_prepared = false
        sd._applied_join_parents = {}
        sd._settled = false
        sd.joined_fields = {}
        if mod:get("benchmark_mode") then
            local mem_kb = collectgarbage("count")
            sd._metrics = {
                t0 = os.clock(),
                before_kb = mem_kb,
                peak_kb = mem_kb,
                work_ms = 0,
                max_slice_ms = 0,
                slices = 0,
                joined_rows = 0,
            }
        end
        sd.promise = promise
        sd.dataset = {}
        local ok, err = pcall(resolved.dataset_function, sd)
        if not ok then
            dataset_manager.fail_dataset(sd, err)
        end
        return promise
    end
end

--Dataset creation helper functions, these functions are available to the dataset creation functions--

--Internal runner for sequential extension phase callbacks--
local function run_extension_phase(self, phase_key)
    local resolved = self._resolved_template
    local list = resolved and resolved[phase_key]
    if not list or #list == 0 then
        return PDI.promise.resolved(true)
    end

    local phase_name = phase_key == "prepares" and "prepare" or "finalize"
    local function format_ext_error(item, err)
        local err_msg
        local stacktrace
        if type(err) == "table" and err.error ~= nil then
            err_msg = tostring(err.error)
            if type(err.stacktrace) == "string" and err.stacktrace ~= "" then
                stacktrace = err.stacktrace
            end
        else
            err_msg = tostring(err)
        end
        local formatted = string.format("Dataset extension failed (dataset=%s, extension=%s, phase=%s): %s",
            tostring(self.name), tostring(item and item.name), phase_name, err_msg)
        if stacktrace then
            return {
                error = formatted,
                stacktrace = stacktrace,
                dataset = self.name,
                extension = item and item.name,
                phase = phase_name,
            }
        end
        return formatted
    end

    local index = 0
    local function next_ext()
        index = index + 1
        local item = list[index]
        if not item then
            return PDI.promise.resolved(true)
        end
        local ok, result = pcall(item.fn, self)
        if not ok then
            return rejected_promise(format_ext_error(item, result))
        end
        if type(result) == "table" and type(result.next) == "function" then
            return result:next(next_ext, function(err)
                return rejected_promise(format_ext_error(item, err))
            end)
        end
        return next_ext()
    end

    return next_ext()
end

local function has_joins_for_parent(resolved, parent_name)
    local joins = resolved and resolved.joins
    if not joins then
        return false
    end
    for i = 1, #joins do
        if joins[i].parent == parent_name then
            return true
        end
    end
    return false
end

--Function to abort dataset generation without publishing partial results--
dataset_manager.fail_dataset = function(self, err)
    if self._settled then
        return
    end
    self._settled = true
    self.promise:reject(err)
    PDI.debug("generate_dataset", "failed")
end

--Function that needs to be called by the dataset creation function to resolve the promise--
dataset_manager.dataset_complete = function(self)
    if self._settled then
        return
    end
    local dataset_name = self.name
    local session = self._session
    local resolved = self._resolved_template or dataset_manager.resolve_dataset(dataset_name, session)
    local dataset_template_hash = resolved and resolved.hash

    if resolved then
        if resolved.prepares and #resolved.prepares > 0 and not self._extensions_prepared then
            dataset_manager.fail_dataset(self,
                "Dataset \""..tostring(dataset_name).."\" completed without calling append_dataset(), so registered prepare extension(s) did not execute")
            return
        end
        if resolved.joins and #resolved.joins > 0 then
            local applied = self._applied_join_parents or {}
            for i = 1, #resolved.joins do
                local parent_name = resolved.joins[i].parent
                if not applied[parent_name] then
                    dataset_manager.fail_dataset(self,
                        "Dataset \""..tostring(dataset_name).."\" completed without matching extension join parent \""..tostring(parent_name).."\"")
                    return
                end
            end
        end
    end

    local function publish()
        if self._settled then
            return
        end
        self._settled = true
        if session then
            session.dataset_template_hash_lookup = session.dataset_template_hash_lookup or {}
            session.datasets = session.datasets or {}
            if self._force then
                session.dataset_template_hash_lookup[dataset_name] = nil
            else
                session.dataset_template_hash_lookup[dataset_name] = dataset_template_hash
            end
            session.datasets[dataset_name] = self.dataset
        end
        if self._metrics then
            local m = self._metrics
            local after_kb = collectgarbage("count")
            if after_kb > m.peak_kb then
                m.peak_kb = after_kb
            end
            local summary = {
                dataset = dataset_name,
                rows = type(self.dataset) == "table" and #self.dataset or 0,
                joined_rows = m.joined_rows,
                wall_ms = (os.clock() - m.t0) * 1000,
                work_ms = m.work_ms,
                max_slice_ms = m.max_slice_ms,
                slices = m.slices,
                before_kb = m.before_kb,
                peak_kb = m.peak_kb,
                after_kb = after_kb,
            }
            dataset_manager.last_benchmark = summary
            local summary_text = string.format(
                "dataset=%s rows=%d joined_rows=%d wall_ms=%.2f work_ms=%.2f max_slice_ms=%.2f slices=%d before_kb=%.1f peak_kb=%.1f after_kb=%.1f",
                tostring(summary.dataset), summary.rows, summary.joined_rows,
                summary.wall_ms, summary.work_ms, summary.max_slice_ms, summary.slices,
                summary.before_kb, summary.peak_kb, summary.after_kb
            )
            if PDI.log_benchmark then
                PDI.log_benchmark("dataset_benchmark", summary_text)
            else
                PDI.debug("dataset_benchmark", summary)
            end
        end
        self.promise:resolve({self.dataset, false, dataset_template_hash})
        PDI.debug("generate_dataset","end")
    end

    run_extension_phase(self, "finalizes")
    :next(function()
        if resolved and resolved.prune_to_legend and resolved.legend then
            return PDI.coroutine_manager.new(prune_to_legend_coroutine, self, resolved.legend)
        end
    end)
    :next(publish, function(err)
        dataset_manager.fail_dataset(self, err)
    end)
end

--Function to append the dataset with a datasource, returns a promise, uses coroutines--
dataset_manager.append_dataset = function(self, datasource_name)
    if not self._initial_source_appended then
        self._initial_source_appended = true
        if self._applied_join_parents and type(datasource_name) == "string" then
            self._applied_join_parents[datasource_name] = true
        end
        local resolved = self._resolved_template
        return PDI.coroutine_manager.new(clone_datasource_coroutine, self, datasource_name)
        :next(function()
            if has_joins_for_parent(resolved, datasource_name) then
                return PDI.coroutine_manager.new(apply_extension_joins_coroutine, self, datasource_name)
            end
        end)
        :next(function()
            if not self._extensions_prepared then
                self._extensions_prepared = true
                return run_extension_phase(self, "prepares")
            end
        end)
        :next(nil, function(err)
            dataset_manager.fail_dataset(self, err)
            return rejected_promise(err)
        end)
    else
        return PDI.coroutine_manager.new(append_datasource_coroutine, self, datasource_name)
        :next(nil, function(err)
            dataset_manager.fail_dataset(self, err)
            return rejected_promise(err)
        end)
    end
end

--Function to iterate over the dataset, returns a promise, uses coroutines--
dataset_manager.iterate_dataset = function(self, calculation_function)
    return PDI.coroutine_manager.new(iterate_dataset_coroutine, self, calculation_function)
end

--Function to iterate over a datasource (required or optional), returns a promise, uses coroutines--
dataset_manager.iterate_datasource = function(self, data_source_name, calculation_function)
    local session = self._session
    local resolved = self._resolved_template or dataset_manager.resolve_dataset(self.name, session)
    local is_required = false
    local is_optional = false
    for _, name in ipairs(resolved and resolved.required_datasources or {}) do
        if name == data_source_name then
            is_required = true
            break
        end
    end
    if not is_required then
        for _, name in ipairs(resolved and resolved.optional_datasources or {}) do
            if name == data_source_name then
                is_optional = true
                break
            end
        end
    end

    if not is_required and not is_optional then
        error("Use of datasource \""..tostring(data_source_name).."\" has not been declared")
    end

    local datasource = session and session.datasources and session.datasources[data_source_name]
    if datasource == nil then
        return PDI.promise.resolved(true)
    end
    return PDI.coroutine_manager.new(iterate_datasource_coroutine, self, datasource, calculation_function)
end

--Function to sort the dataset, returns a promise, uses coroutines--
dataset_manager.sort_dataset = function(self, sort_function)
    return PDI.coroutine_manager.new(sort_dataset_coroutine, self, sort_function)
end

--Array with the functions that will be made available to the dataset creation functions--
function_set = {
    append_dataset = dataset_manager.append_dataset,
    iterate_dataset = dataset_manager.iterate_dataset,
    iterate_datasource = dataset_manager.iterate_datasource,
    sort_dataset = dataset_manager.sort_dataset,
    complete_dataset = dataset_manager.dataset_complete,
    fail_dataset = dataset_manager.fail_dataset,
}
return dataset_manager 
