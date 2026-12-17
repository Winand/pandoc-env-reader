--[[
    Space https://github.com/jgm/pandoc/issues/7579
    Lua string utils https://gist.github.com/kgriffs/124aae3ac80eefe57199451b823c24ec
]]

local grammar = re.compile[[
    braces <- '{{' {content*} '}}'
    content <- (!'{{' !'}}' .)+ / braces
]]
local name = "([%w_]+)%[?(-?%d*)%]?"  -- VAR or VAR[0]
local opt_name = "([%w_]*)%[?(-?%d*)%]?"  -- VAR or VAR[0]
local cmp_chars = "[=!<>~]"
local patterns = {
    variable = "^"..name.."$",  -- VAR or VAR[0]
    assign = "^"..name..'%s*(:?)=%s*"(.-)"$',
    default = "^"..name..":%-(.+)$",
    -- Condition: {{VAR="literal":+text}} (comparison with a literal)
    if_condition_lit = "^"..name..'%s*('..cmp_chars..'*)%s*"(.-)"%s*:%+(.+)$',
    -- Condition: {{VAR:+text}} (defined), {{VAR=RHS:+text}} (comparison with a variable)
    if_condition = "^"..name.."%s*("..cmp_chars.."*)%s*"..opt_name.."%s*:%+(.+)$",
    substring = "^"..name..":%s*(-?%d*):?%s*(-?%d*)$",
    length = "^#"..name.."$",
    prefix = "^"..name.."#(.+)$",
    suffix = "^"..name.."%%(.+)$",
    uppercase = "^"..name.."%^(%^?)$",
    lowercase = "^"..name..",(,?)$",
    replace = "^"..name.."/(/?)(.-)/(.+)$",
    include = "^<%s*(.-)%s*$",
}
local env_overrides = {}
local include_stack = {}

-- Comparators available to the `if_condition` / `if_not_condition`
-- conditionals. Numeric operators fall back to plain string comparison
-- when either side isn't a number, so they also work on text values.
-- Add entries here (and, if needed, new operator characters to the
-- `[=!<>]*` class above) to support more comparisons.
---@param a? string
---@param b? string
local function try_numeric(a, b)
    local na, nb = tonumber(a), tonumber(b)
    if na and nb then return na, nb end
    return a, b
end

local comparators = {
    ["=="]  = function(a, b) return a == b end,
    ["!="] = function(a, b) return a ~= b end,
    ["<"]  = function(a, b) local x, y = try_numeric(a, b); return x < y end,
    [">"]  = function(a, b) local x, y = try_numeric(a, b); return x > y end,
    ["<="] = function(a, b) local x, y = try_numeric(a, b); return x <= y end,
    [">="] = function(a, b) local x, y = try_numeric(a, b); return x >= y end,
}
-- Aliases for comparators
comparators["="] = comparators["=="]
comparators["~="] = comparators["!="]

---@param name string
---@param index? string
---@return string?
local function getenv(name, index)
    -- get environment variable by name
    -- supports space separated arrays
    local val = env_overrides[name] or os.getenv(name)
    if not val then return end

    if not index or index == '' then return val end
    local index = math.tointeger(index)
    assert(index, "index is not an integer")

    local i = 0
    local items = {}  -- temp table for negative indexing
    for item in val:gmatch("%S+") do
        if index < 0 then
            table.insert(items, item)
        elseif i == index then
            return item
        end
        i = i + 1
    end
    if index < 0 then return items[1 + #items + index] end
end

---Get the stem of a filename
---@param filepath string Path to file or file name
local function stem(filepath)
    -- with outer parentheses only the first value is returned
    return (pandoc.path.split_extension(pandoc.path.filename(filepath)))
end

---@param name string
---@param index? string
---@param default string
local function Var_default(name, index, default)
    -- Default value
    local val = getenv(name, index)
    if not val then return default end
    return val
end

---@param lhs? string
---@param op string
---@param rhs? string
local function compare(lhs, op, rhs)
    local cmp = comparators[op]
    if cmp == nil then error("Comparator '"..op.."' not supported") end
    return cmp(lhs, rhs)
end

---@param name string
---@param index string
---@param op string
---@param lit? string
---@param text string
local function Var_if_condition(name, index, op, lit, text)
    -- {{VAR:+text}}     -> text if VAR is defined, else ""
    -- {{VAR=RHS:+text}} -> text if VAR matches RHS, else ""
    local lhs_val = getenv(name, index)
    if op == "" then  -- var defined
        if lhs_val then return text end
        return ""
    end
    if compare(lhs_val, op, lit) then
        return text
    end
    return ""
end

---@param name string
---@param index string
---@param offset? string|integer
---@param length? string|integer
local function Var_substring(name, index, offset, length)
    -- Substring Expansion
    -- https://unix.stackexchange.com/q/144298
    local val = getenv(name, index)
    if not val then return end

    if not offset or offset == '' then offset = 0 else offset = math.tointeger(offset) end
    assert(offset, "offset is nil")
    if not length or length == '' then length = 9999 else length = math.tointeger(length) end
    assert(length, "length is nil")

    local to
    if offset >= 0 then offset = offset + 1 end
    if length < 0 then to = #val + length else to = offset + length - 1 end
    local result = val:sub(offset, to)
    return result
end

---@param name string
---@param index string
local function Var_length(name, index)
    -- Length of a variable value
    local val = getenv(name, index)
    if not val then return 0 end
    return #val
end

---@param name string
---@param index string
---@param prefix string
local function Var_remove_prefix(name, index, prefix)
    -- Remove prefix (Lua patterns supported)
    local val = getenv(name, index)
    if not val then return end
    return val:gsub("^"..prefix, "", 1)
end

---@param name string
---@param index string
---@param suffix string
local function Var_remove_suffix(name, index, suffix)
    -- Remove suffix (Lua patterns supported)
    local val = getenv(name, index)
    if not val then return end
    return val:gsub(suffix.."$", "", 1)
end

---@param name string
---@param index string
---@param all string
local function Var_uppercase(name, index, all)
    -- Convert first or all characters to upper case (does not support patterns!)
    local val = getenv(name, index)
    if not val then return end
    if all and all ~= "" then return val:upper() end
    return val:sub(1, 1):upper() .. val:sub(2)
end

---@param name string
---@param index string
---@param all string
local function Var_lowercase(name, index, all)
    -- Convert first or all characters to lower case (does not support patterns!)
    local val = getenv(name, index)
    if not val then return end
    if all and all ~= "" then return val:lower() end
    return val:sub(1, 1):lower() .. val:sub(2)
end

---@param name string
---@param index string
---@param old string
---@param new string
---@param all string
local function Var_replace(name, index, old, new, all)
    -- Replace substring (Lua patterns supported)
    local val = getenv(name, index)
    if not val then return end
    if all and all ~= "" then return (val:gsub(old, new)) end
    return (val:gsub(old, new, 1))  -- parentheses force to return only the first value
end

---@param name string
---@param value string
---@param ret string
local function Var_assign(name, value, ret)
    -- Assing a value to a variable and optionally return it
    env_overrides[name] = value
    if ret == ":" then return value end
    return ""
end

---@param path string
local function Var_include(path)
    -- Include a file in-place
    if include_stack[path] then error("Circular dependency on '"..path.."'") end

    local f, err = io.open(path, "r")
    if not f then error("Cannot open '"..path.."': "..tostring(err)) end
    local contents, err = f:read("a")
    if not contents then error("Cannot read '"..path.."': "..tostring(err)) end
    if contents then contents = contents:gsub("\r?\n$", "") end  -- remove trailing new line
    f:close()

    return replace_vars(contents, path)
end

---@param path string
---@param base_dir? string
local function resolve_path(path, base_dir)
    if base_dir then  -- when `path` is absolute, base_dir is ignored
        path = pandoc.path.join{base_dir, path}
    end
    return pandoc.path.normalize(path)
end

---@class ReMatchable
---@field match fun(self: ReMatchable, pattern: string, init?: integer): ...
---@param expr ReMatchable
---@param base_dir string
function replace_var(expr, base_dir)
    -- Match and replace a single template field

    -- Default value (!! should go earlier than a substring match)
    local name, idx, default = expr:match(patterns.default)
    if name then return Var_default(name, idx, default) end
    -- Return a specified value if a var is defined or an optional
    -- comparison with variable or literal is true: {{VAR:+text}} or {{VAR=RHS:+text}}
    ---@type string?, string, string, string?, string
    local name, idx, op, lit, text = expr:match(patterns.if_condition_lit)
    if name then return Var_if_condition(name, idx, op, lit, text) end
    ---@type string?, string, string, string, string, string
    local name, idx, op, rhs, rhs_idx, text = expr:match(patterns.if_condition)
    if rhs then lit = getenv(rhs, rhs_idx) end  -- resolve RHS value if expression matched
    if name then return Var_if_condition(name, idx, op, lit, text) end
    -- Substring Expansion
    ---@type string?, string, string, string
    local name, idx, offset, length = expr:match(patterns.substring)
    if name then return Var_substring(name, idx, offset, length) end
    -- Variable length
    local name, idx = expr:match(patterns.length) ---@type string?, string
    if name then return Var_length(name, idx) end
    -- Remove prefix
    local name, idx, prefix = expr:match(patterns.prefix) ---@type string?, string, string
    if name then return Var_remove_prefix(name, idx, prefix) end
    -- Remove suffix
    local name, idx, suffix = expr:match(patterns.suffix) ---@type string?, string, string
    if name then return Var_remove_suffix(name, idx, suffix) end
    -- Upper case
    local name, idx, all = expr:match(patterns.uppercase) ---@type string?, string, string
    if name then return Var_uppercase(name, idx, all) end
    -- Lower case
    local name, idx, all = expr:match(patterns.lowercase) ---@type string?, string, string
    if name then return Var_lowercase(name, idx, all) end
    -- Substring replacement
    ---@type string?, string, string, string, string
    local name, idx, all, old, new = expr:match(patterns.replace)
    if name then return Var_replace(name, idx, old, new, all) end
    -- Expression is a variable name
    local name, idx = expr:match(patterns.variable) ---@type string?, string
    if name then return getenv(name, idx) end
    -- Set or update a variable
    ---@type string?, string, string, string
    local name, idx, ret, lit = expr:match(patterns.assign)
    if (name and idx == "") then return Var_assign(name, lit, ret) end
    -- Include an external file
    local path = expr:match(patterns.include) ---@type string?
    if path and path ~= "" then return Var_include(resolve_path(path, base_dir)) end
end

---@param text string
---@param filepath string
function replace_vars(text, filepath)
    -- Recursively replace all template fields in a string
    local base_dir = pandoc.path.directory(filepath)
    if base_dir == "" then base_dir = "." end  -- fallback to current directory

    ---@param text string
    local function replace_recursive(text)
        local expr = re.gsub(text, grammar, replace_recursive)
        return replace_var(expr, base_dir) or ("{{!!" .. expr .. "}}")
    end
    local path = resolve_path(filepath)
    include_stack[path] = true
    local result = re.gsub(text, grammar, replace_recursive)
    include_stack[path] = nil
    return result
end

Extensions = {}
local input_formats = {}  -- all available input formats
local _, _input_formats, _ = pandoc.system.command("pandoc", {"--list-input-formats"})
for fmt in _input_formats:gmatch("[^\r\n]+") do
    Extensions[fmt] = false
    input_formats[fmt] = true
end
-- Support all available extensions, activate the default ones (see pandoc --list-extensions)
local _, _extensions, _ = pandoc.system.command("pandoc", {"--list-extensions"})
for ext_status in _extensions:gmatch("[^\r\n]+") do
    local enabled, ext = ext_status:match("([%+%-])(.+)")
    Extensions[ext] = enabled == "+"
end

function Reader(input, reader_options)
    -- input is a table of objects with attributes .name and .text
    local specified_format
    for i, ext in ipairs(reader_options.extensions) do
        if input_formats[ext] then --input format found in the extension list
            specified_format = ext
            table.remove(reader_options.extensions, i)
            break
        end
    end

    local docs = {}
    for i, file in ipairs(input) do  -- ipairs iterates table elements in order
        local format = specified_format or pandoc.format.from_path(file.name) or "markdown"
        local a = os.clock()
        env_overrides["__name__"] = pandoc.path.filename(file.name)
        env_overrides["__stem__"] = stem(file.name)
        local text = replace_vars(file.text, file.name)
        io.stderr:write(string.format("%d %s (%s): variables resolved in %.6fs\n",
                            i, file.name, format, os.clock() - a))
        table.insert(docs,
            pandoc.read(text, format, reader_options)
        )
    end

    if #docs == 1 then return docs[1] end

    local combined_doc = pandoc.Pandoc({})
    for _, doc in ipairs(docs) do
        combined_doc.blocks:extend(doc.blocks)
        for k, v in pairs(doc.meta) do
            combined_doc.meta[k] = v
        end
    end
    return combined_doc
end
