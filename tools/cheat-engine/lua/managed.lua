--- `mono_`'s functions, for the game's C# in Mono, IL2CPP and CoreCLR. Classes, methods, fields, images and types are
--- numbers that only these functions know. Addresses of code, objects and statics are real.

local define = require("./define")
local addresses = require("./addresses")
local def = define.def

local pointer = string.packsize("T")

--- The game's runtime, or nil.
local function running()
    for _, r in ipairs(wraith:managed():all()) do
        if r:info().game then return r end
    end
end

local function runtime() return running() or error("the game has no C# running", 0) end

--- What `f` gives, or nil if it raises.
local function try(f, ...)
    local ok, v = pcall(f, ...)
    if ok then return v end
end

--------------------------------------------------------------------------------------------------
-- Numbers for things

local things, numbers = {}, {}

--- The number of a thing, by what it is and a name of its own.
local function number_of(kind, name, thing)
    local key = kind .. " " .. name
    if not numbers[key] then
        local n = 0x10000 + #things * 16
        thing.kind, thing.name = kind, name
        things[#things + 1] = thing
        numbers[key] = n
    end
    return numbers[key]
end

local function thing(kind, n)
    local t = math.type(n) == "integer" and n % 16 == 0 and things[(n - 0x10000) // 16 + 1]
    return t and t.kind == kind and t or nil
end

--- Arguments that are numbers of ours, or an address for a class's object.
for _, kind in ipairs({ "class", "method", "field", "image", "type" }) do
    define.kinds["mono" .. kind] = function(n) return thing(kind, n) or error("a C# " .. kind .. "'s number", 0) end
end

--- `Game.Player+Stats` and `Game.Player/Stats` are `Game.Player.Stats` to Wraith.
local function plain(name) return (name:gsub("[+/]", ".")) end

--- The class called `name` in full, or nil.
local function class_named(name)
    if name == "" then return nil end
    local n = numbers["class " .. name]
    if n then return n end
    local c = try(function() return runtime():find(name) end)
    return c and number_of("class", c.name, { image = c.image, parent = c.parent, shape = c.shape, size = c.size })
end

local function image_named(name) return number_of("image", name, {}) end

--- Every class in an image, once read, and what it's in: `{ namespace, simple }` by full name.
local function classes_in(image)
    if image.classes then return image.classes, image.parts end
    local all, names = runtime():classes(image.name), {}
    for _, c in ipairs(all) do names[c.name] = true end
    image.parts = {}
    for _, c in ipairs(all) do
        local outer, simple = c.name:match("^(.*)%.([^.<]+.*)$")
        local nested = outer and names[outer]
        image.parts[c.name] = { namespace = nested and "" or outer or "", simple = simple or c.name, outer = nested and outer or nil }
    end
    image.classes = all
    return all, image.parts
end

local function parts_of(class)
    local _, parts = classes_in(thing("image", image_named(class.image)))
    return parts[class.name] or { namespace = class.name:match("^(.*)%.[^.]+$") or "", simple = class.name:match("[^.]+$") }
end

--- `class`, then each it's based on.
local function bases(class, deep)
    local out = { class }
    while deep and class.parent ~= "" do
        class = thing("class", class_named(class.parent))
        if not class then break end
        out[#out + 1] = class
    end
    return out
end

--------------------------------------------------------------------------------------------------
-- Types

local element = {
    ["System.Void"] = 1, ["System.Boolean"] = 2, ["System.Char"] = 3, ["System.SByte"] = 4, ["System.Byte"] = 5,
    ["System.Int16"] = 6, ["System.UInt16"] = 7, ["System.Int32"] = 8, ["System.UInt32"] = 9, ["System.Int64"] = 10,
    ["System.UInt64"] = 11, ["System.Single"] = 12, ["System.Double"] = 13, ["System.String"] = 14, ["System.IntPtr"] = 24,
    ["System.UIntPtr"] = 25, ["System.Object"] = 28,
}

--- Names for `MONO_TYPE_` constants.
local element_names = {
    END = 0, VOID = 1, BOOLEAN = 2, CHAR = 3, I1 = 4, U1 = 5, I2 = 6, U2 = 7, I4 = 8, U4 = 9, I8 = 10, U8 = 11, R4 = 12, R8 = 13,
    STRING = 14, PTR = 15, BYREF = 16, VALUETYPE = 17, CLASS = 18, VAR = 19, ARRAY = 20, GENERICINST = 21, TYPEDBYREF = 22, I = 24,
    U = 25, FNPTR = 27, OBJECT = 28, SZARRAY = 29, MVAR = 30, ENUM = 85,
}
for name, n in pairs(element_names) do _G["MONO_TYPE_" .. name] = n end
FIELD_ATTRIBUTE_STATIC, FIELD_ATTRIBUTE_LITERAL, METHOD_ATTRIBUTE_STATIC = 0x10, 0x40, 0x10

--- Which of those a type is.
local function element_of(name)
    if element[name] then return element[name] end
    if name:sub(-1) == "&" then return MONO_TYPE_BYREF end
    if name:sub(-1) == "*" then return MONO_TYPE_PTR end
    if name:sub(-2) == "[]" then return MONO_TYPE_SZARRAY end
    if name:sub(-1) == "]" then return MONO_TYPE_ARRAY end
    if name:sub(-1) == ">" then return MONO_TYPE_GENERICINST end
    local c = thing("class", class_named(name))
    if c and c.shape ~= "object" then return MONO_TYPE_VALUETYPE end
    return MONO_TYPE_CLASS
end

local function type_named(name) return number_of("type", name, {}) end

local value_types = {
    [2] = vtByte, [3] = vtWord, [4] = vtByte, [5] = vtByte, [6] = vtWord, [7] = vtWord, [8] = vtDword, [9] = vtDword,
    [10] = vtQword, [11] = vtQword, [12] = vtSingle, [13] = vtDouble,
}
def("monoTypeToVarType", "int kind", function(kind)
    return value_types[kind] or (kind == MONO_TYPE_VALUETYPE or kind == MONO_TYPE_ENUM) and vtDword or vtPointer
end)

def("mono_type_getFullName", "monotype type", function(t) return t.name end)
def("mono_type_get_type", "monotype type", function(t) return element_of(t.name) end)
def("mono_type_is_byref", "monotype type", function(t) return t.name:sub(-1) == "&" end)
def("mono_type_get_ptr_type", "monotype type", function(t) return t.name:find("[*&]$") and type_named(t.name:sub(1, -2)) or nil end)

local function class_of_type(t) return class_named((t.name:gsub("[*&]$", ""))) end
def("mono_type_get_class", "monotype type", class_of_type)
def("mono_type_getClass", "monotype type", class_of_type)
def("mono_getClassFromMonoType", "monotype type", class_of_type)
def("mono_ptr_class_get", "monotype type", class_of_type)
def("mono_class_get_type", "monoclass class", function(c) return type_named(c.name) end)

--------------------------------------------------------------------------------------------------
-- The runtime and its images

--- Whether there's any C# to ask of. Nothing has to be launched.
monopipe = nil
local function is_there() return running() ~= nil end
def("LaunchMonoDataCollector", "", function()
    if not is_there() then return 0 end
    monopipe = define.nothing
    return addresses.native:processId()
end)
def("mono_initialize", "", is_there)
def("mono_isil2cpp", "", function() return is_there() and running():info().kind == "il2cpp" end)

local domain = 1
def("mono_enumDomains", "", function() return is_there() and { domain } or {} end)
def("mono_setCurrentDomain", "", function() return true end)

local function images()
    local out = {}
    for i, name in ipairs(running() and running():images() or {}) do out[i] = image_named(name) end
    return out
end

-- An assembly's image has the same number
def("mono_enumAssemblies", "", images)
def("mono_enumAssembliesOld", "", images)
def("mono_getImageFromAssembly", "monoimage image", function(i) return image_named(i.name) end)
def("mono_image_get_name", "monoimage image", function(i) return (i.name:gsub("%.dll$", "")) end)
def("mono_image_get_filename", "monoimage image", function(i) return i.name end)
def("mono_enumImages", "call each", function(each)
    for _, i in ipairs(images()) do each(i) end
end)
def("mono_enumImagesEx", "any? domain", function()
    local out = {}
    for i, n in ipairs(images()) do out[i] = { Image = n, Path = thing("image", n).name } end
    return out
end)

local function classes(image)
    local all, parts = classes_in(image)
    local out = {}
    for i, c in ipairs(all) do
        local n = number_of("class", c.name, { image = c.image, parent = c.parent, shape = c.shape })
        out[i] = { class = n, classname = parts[c.name].simple, namespace = parts[c.name].namespace }
    end
    return out
end
def("mono_image_enumClasses", "monoimage image", classes)
def("mono_image_enumClassesEx", "monoimage image", classes)

--------------------------------------------------------------------------------------------------
-- Classes

local function find(namespace, name)
    name = plain(name)
    return class_named(namespace ~= "" and namespace .. "." .. name or name)
end
def("mono_findClass", "text namespace, text name", find)
def("mono_findClass2", "text namespace, text name", find)

local function find_in(image, namespace, name)
    local n = find(namespace, name)
    return n and thing("class", n).image == image.name and n or nil
end
def("mono_image_findClass", "monoimage image, text namespace, text name", find_in)
def("mono_image_findClassSlow", "monoimage image, text namespace, text name", find_in)
def("mono_getAssemblyNameFromClassName", "text name", function(name)
    local c = thing("class", class_named(plain(name)))
    return c and (c.image:gsub("%.dll$", "")) or nil
end)

def("mono_class_getName", "monoclass class", function(c) return parts_of(c).simple end)
def("mono_class_getNamespace", "monoclass class", function(c) return parts_of(c).namespace end)
def("mono_class_getFullName", "monoclass class", function(c) return c.name end)
def("mono_class_getImage", "monoclass class", function(c) return image_named(c.image) end)
def("mono_class_getParent", "monoclass class", function(c) return class_named(c.parent) or 0 end)
def("mono_class_getNestingType", "monoclass class", function(c)
    local outer = parts_of(c).outer
    return outer and class_named(outer)
end)
def("mono_class_getNestedTypes", "monoclass class", function(c)
    local all, parts = classes_in(thing("image", image_named(c.image)))
    local out = {}
    for _, x in ipairs(all) do
        if parts[x.name].outer == c.name then out[#out + 1] = class_named(x.name) end
    end
    return out
end)
def("mono_class_isEnum", "monoclass class", function(c) return c.shape == "enumeration" end)
def("mono_class_isValueType", "monoclass class", function(c) return c.shape ~= "object" end)
def("mono_class_IsPrimitive", "monoclass class", function(c)
    local kind = element[c.name]
    return kind ~= nil and (kind >= 2 and kind <= 13 or kind == 24 or kind == 25)
end)
def("mono_class_isStruct", "monoclass class", function(c) return c.shape == "value" and not mono_class_IsPrimitive(class_named(c.name)) end)
def("mono_class_isgeneric", "monoclass class", function(c) return c.name:find("[<`]") ~= nil end)
def("mono_class_isSubClassOf", "monoclass class, monoclass parent", function(c, parent)
    for i, b in ipairs(bases(c, true)) do
        if i > 1 and b.name == parent.name then return true end
    end
    return false
end)
def("mono_class_getArrayElementClass", "monoclass class", function(c) return class_named((c.name:gsub("%[[,]*%]$", ""))) end)

--- A class's own number, as nothing here needs its table.
def("mono_class_getVTable", "any domain, monoclass class", function(_, c) return class_named(c.name) end)

--------------------------------------------------------------------------------------------------
-- Fields

--- A class's own fields, with a number each.
local function fields_of(class)
    if class.fields then return class.fields end
    class.fields = {}
    for i, f in ipairs(runtime():fields(class.name)) do
        class.fields[i] = number_of("field", class.name .. ":" .. f.name, { class = class, short = f.name, type = f.type, offset = f.offset, value = f.value })
    end
    return class.fields
end

local function static_address(field) return try(function() return runtime():address(field.name) end) end

--- Where the first of a class's statics is, which their offsets are from.
local function statics_of(class)
    if class.statics then return class.statics end
    for _, n in ipairs(fields_of(class)) do
        local f = thing("field", n)
        local at = not f.offset and not f.value and static_address(f)
        if at and (not class.statics or at < class.statics) then class.statics = at end
    end
    return class.statics
end
def("mono_class_getStaticFieldAddress", "any domain, monoclass class", function(_, c) return statics_of(c) or 0 end)

--- What's read of a field, with a static's offset looked for as it's asked for, since that can run code of the game's.
local function described(n)
    local f = thing("field", n)
    local is_static, is_const = not f.offset, f.value ~= nil
    return setmetatable({
        field = n,
        type = type_named(f.type),
        monotype = element_of(f.type),
        parent = class_named(f.class.name),
        offset = f.offset,
        flags = (is_static and FIELD_ATTRIBUTE_STATIC or 0) | (is_const and FIELD_ATTRIBUTE_LITERAL or 0),
        isStatic = is_static,
        isConst = is_const,
        name = f.short,
        typename = f.type,
    }, { __index = function(t, k)
        if k ~= "offset" then return nil end
        local at = not is_const and static_address(f)
        t.offset = at and at - statics_of(f.class) or 0
        return t.offset
    end })
end

def("mono_class_enumFields", "monoclass class, bool? inherited", function(c, inherited)
    local out = {}
    for _, b in ipairs(bases(c, inherited)) do
        for _, n in ipairs(fields_of(b)) do out[#out + 1] = described(n) end
    end
    return out
end)

def("mono_class_getEnumValues", "monoclass class", function(c)
    local out = {}
    for _, n in ipairs(fields_of(c)) do
        local f = thing("field", n)
        if f.value then out[f.short] = f.value end
    end
    return out
end)

def("mono_field_getClass", "monofield field", function(f) return class_named(f.class.name) end)
def("mono_field_get_type", "monofield field", function(f) return type_named(f.type) end)

--------------------------------------------------------------------------------------------------
-- Values

--- What a table gets for a value of C#'s.
local function from_managed(v)
    if type(v) ~= "table" then return nil end
    for _, kind in ipairs({ "flag", "integer", "number", "text", "object" }) do
        if v[kind] ~= nil then return v[kind] end
    end
end

--- A value as one of type `wanted`, given that or `{ type = ..., value = ... }`.
local function to_managed(v, wanted)
    if type(v) == "table" then v = v.value end
    if v == nil then return "none" end
    if type(v) == "boolean" then return { flag = v } end
    if type(v) == "string" then return { text = v } end
    if wanted == "System.Boolean" then return { flag = v ~= 0 } end
    if wanted == "System.Single" or wanted == "System.Double" then return { number = v } end
    if math.type(v) == "float" then return { number = v } end
    if v == 0 and element_of(wanted) == MONO_TYPE_CLASS then return "none" end
    return { integer = v }
end

local function get_static(f) return from_managed(runtime():getStatic(f.name)) end
local function set_static(f, v) runtime():setStatic(f.name, to_managed(v, f.type)) end
def("mono_getStaticFieldValue", "any table, monofield field", function(_, f) return get_static(f) end)
def("mono_setStaticFieldValue", "any table, monofield field", function(_, f, v) set_static(f, v) end)
def("mono_class_getStaticFieldValue", "any class, monofield field", function(_, f) return get_static(f) end)
def("mono_class_setStaticFieldValue", "any class, monofield field", function(_, f, v) set_static(f, v) end)

--------------------------------------------------------------------------------------------------
-- Methods

--- A class's own methods, with a number each.
local function methods_of(class)
    if class.methods then return class.methods end
    class.methods = {}
    for i, m in ipairs(runtime():methods(class.name)) do
        local types = {}
        for j, p in ipairs(m.params) do types[j] = p.type end
        local full = ("%s:%s(%s)"):format(class.name, m.name, table.concat(types, ","))
        class.methods[i] = number_of("method", full, { class = class, short = m.name, params = m.params, types = types, type = m.type, is_static = m.isStatic })
    end
    return class.methods
end

def("mono_class_enumMethods", "monoclass class, bool? inherited", function(c, inherited)
    local out = {}
    for _, b in ipairs(bases(c, inherited)) do
        for _, n in ipairs(methods_of(b)) do
            local m = thing("method", n)
            out[#out + 1] = { method = n, name = m.short, flags = m.is_static and METHOD_ATTRIBUTE_STATIC or 0, parent = class_named(b.name) }
        end
    end
    table.sort(out, function(a, b) return a.name < b.name end)
    return out
end)

--- C#'s own names for types, as a method can be asked for by.
local short_types = {
    bool = "System.Boolean", char = "System.Char", sbyte = "System.SByte", byte = "System.Byte", int16 = "System.Int16",
    uint16 = "System.UInt16", short = "System.Int16", ushort = "System.UInt16", int = "System.Int32", uint = "System.UInt32",
    long = "System.Int64", ulong = "System.UInt64", single = "System.Single", float = "System.Single", double = "System.Double",
    string = "System.String", object = "System.Object", intptr = "System.IntPtr",
}

--- `name` in `class` or one it's based on, with parameters of `types` if they're given.
local function find_method(class, name, types)
    for _, b in ipairs(bases(class, true)) do
        for _, n in ipairs(methods_of(b)) do
            local m = thing("method", n)
            local fits = m.short == name and (not types or #types == #m.types)
            for i, t in ipairs(fits and types or {}) do
                local has = m.types[i]
                fits = fits and (has == t or has == short_types[t:lower()] or has:match("[^.]+$") == t)
            end
            if fits then return n end
        end
    end
end

def("mono_class_findMethod", "monoclass class, text name", function(c, name) return find_method(c, name) end)
def("mono_findMethod", "text namespace, text class, text name", function(namespace, class, name)
    local c = thing("class", find(namespace, class))
    return c and find_method(c, name)
end)

--- Finds `Game.Player:Heal`, or `Game.Player:Heal(int,string)` for one overload.
local function find_described(text)
    local class, name, params = plain(text):match("^%s*([^:]+)::?([^:(%s]+)%s*(%(?.*)$")
    local c = class and thing("class", class_named(class))
    if not c then return nil end
    local types
    if params ~= "" then
        types = {}
        for t in params:gsub("[()]", ""):gmatch("[^,%s]+") do types[#types + 1] = t end
    end
    return find_method(c, name, types)
end
def("mono_image_findMethodByDesc", "monoimage image, text description", function(image, text)
    local n = find_described(text)
    return n and thing("method", n).class.image == image.name and n or nil
end)
def("mono_findMethodByDesc", "text assembly, text description", function(_, text) return find_described(text) end)

def("mono_findMethodWithParameters", "text namespace, text class, text name, any types", function(namespace, class, name, types)
    local c = thing("class", find(namespace, class))
    return c and find_method(c, name, types)
end)

def("mono_method_getName", "monomethod method", function(m) return m.short end)
def("mono_method_getFullName", "monomethod method", function(m) return m.name end)
def("mono_method_getClass", "monomethod method", function(m) return class_named(m.class.name) end)
def("mono_method_getFlags", "monomethod method", function(m) return m.is_static and METHOD_ATTRIBUTE_STATIC or 0 end)

--- Its parameters' types, their names, and what it returns.
def("mono_method_getSignature", "monomethod method", function(m)
    local names = {}
    for i, p in ipairs(m.params) do names[i] = p.name end
    return table.concat(m.types, ","), names, m.type
end)
def("mono_method_get_parameters", "monomethod method", function(m)
    local out = { parameters = {}, returnmonotype = type_named(m.type), returntype = element_of(m.type) }
    for i, p in ipairs(m.params) do
        out.parameters[i] = { name = p.name, monotype = type_named(p.type), type = element_of(p.type) }
    end
    return out
end)

--- The address of its code.
def("mono_compile_method", "monomethod method", function(m) return try(function() return runtime():address(m.name) end) or 0 end)

--- Gives what it returns, or nil and why.
def("mono_invoke_method", "any domain, monomethod method, any? object, any? args", function(_, m, object, args)
    local given = {}
    if not m.is_static then given[1] = { object = define.kinds.address(object) } end
    for i, t in ipairs(m.types) do given[#given + 1] = to_managed(args and args[i], t) end
    local ok, result = pcall(function() return runtime():invoke(m.name, given) end)
    if not ok then return nil, type(result) == "table" and result.message or tostring(result) end
    return from_managed(result)
end)

--------------------------------------------------------------------------------------------------
-- Objects

--- Its class, and that's name.
def("mono_object_getClass", "place? object", function(at)
    local name = at and try(function() return runtime():classOf(at) end)
    if name then return class_named(name), name end
end)

--- Where a boxed value is, past its header.
def("mono_object_unbox", "address object", function(at)
    return at + (running() and running():info().kind == "coreclr" and pointer or 2 * pointer)
end)

--- Runs its constructor too, so there's nothing for `mono_object_init` to do.
def("mono_object_new", "monoclass class", function(c) return from_managed(runtime():invoke(c.name .. ":.ctor", {})) end)
def("mono_object_init", "any object", function() return true end)

def("mono_string_readString", "place? object", function(at) return at and try(function() return runtime():textOf(at) end) end)

--- The text itself, which every call here takes for a string.
def("mono_new_string", "any domain, text text", function(_, text) return text end)

def("mono_object_enumValues", "address object", function(at)
    local c = thing("class", (mono_object_getClass(at)))
    local out = {}
    for _, b in ipairs(c and bases(c, true) or {}) do
        for _, n in ipairs(fields_of(b)) do
            local f = thing("field", n)
            if f.offset then out[f.short] = from_managed(try(function() return runtime():get(at, f.short) end)) end
        end
    end
    return out
end)

local sizes = { [2] = 1, [3] = 2, [4] = 1, [5] = 1, [6] = 2, [7] = 2, [8] = 4, [9] = 4, [10] = 8, [11] = 8, [12] = 4, [13] = 8 }

--- An array's count comes after its header and bounds, then its items.
def("mono_arrayinstance_getCount", "address array", function(at) return readInteger(at + (is_there() and mono_array_header() - pointer)) end)

--- How far an array's first item is from its start.
function mono_array_header()
    return runtime():info().kind == "coreclr" and 2 * pointer or 4 * pointer
end

def("mono_array_element_size", "monoclass class", function(c)
    local name = c.name:gsub("%[[,]*%]$", "")
    local kind = element_of(name)
    if sizes[kind] then return sizes[kind] end
    if kind ~= MONO_TYPE_VALUETYPE then return pointer end
    return runtime():find(name).size - (runtime():info().kind == "coreclr" and pointer or 2 * pointer)
end)
def("mono_arrayinstance_getItemAddress", "address array, int index", function(at, i)
    local size = mono_array_element_size((mono_object_getClass(at)))
    return at + mono_array_header() + i * size
end)
def("mono_array_new", "monoclass class, int count", function(c, count)
    local kind = runtime():typeObject(c.name)
    return from_managed(runtime():invoke("System.Array:CreateInstance(System.Type,System.Int32)", { { object = kind }, { integer = count } }))
end)

--------------------------------------------------------------------------------------------------
-- Names in addresses

def("mono_isValidName", "text name", function(name) return name:find("^[%w_.<>`]+$") ~= nil end)

--- `Game.Player:Heal` in its parts.
def("mono_splitSymbol", "text symbol", function(symbol)
    local class, method = symbol:match("^(.-)::?([^:]+)$")
    class = class or symbol
    return { namespace = class:match("^(.*)%.[^.]+$") or "", classname = class:match("[^.]+$") or "", methodname = method or "" }
end)

--- `getAddress("Game.Player:Heal")` finds a method's code, and `Game.Player:count` a static.
addresses.lookups[#addresses.lookups + 1] = function(text)
    local class, name = plain(text):match("^([%a_][%w_.<>`]*)::?([%w_.<>`]+%(?[%w_.,<>`%[%]]*%)?)$")
    if not class or not is_there() then return nil end
    return try(function() return runtime():address(class .. ":" .. name) end)
end
