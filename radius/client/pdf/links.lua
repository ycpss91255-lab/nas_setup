local function cross_file(link)
    local target = link.target
    if target:sub(1, 1) == "#" or target:find("://", 1, true) then return nil end
    local rel = target:gsub("#.*$", ""):gsub("%.md$", ".pdf")
    local path = rel:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end):gsub("^%.%./", "")
    local text = pandoc.utils.stringify(link.content)
    link.target = rel
    if text:gsub("%.md$", ".pdf") == path then
        link.content = {pandoc.Str(path)}
        return link
    end
    return {link, pandoc.Str(rel:sub(1, 3) == "../" and "（檔案：上一層資料夾的 " or "（檔案："), pandoc.Code(path), pandoc.Str("）")}
end

local function unescape(s)
    return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

local ids, count = {}, 0

local function rename(el)
    if el.identifier == "" then return nil end
    count = count + 1
    ids[el.identifier] = "h" .. count
    el.identifier = ids[el.identifier]
    return el
end

local function link_to(link)
    if link.target:sub(1, 1) ~= "#" then return cross_file(link) end
    local id = ids[unescape(link.target:sub(2))]
    if not id then return nil end
    link.target = "#" .. id
    return link
end

return {{Header = rename}, {Link = link_to}}
