function Link(link)
    local target = link.target
    if target:sub(1, 1) == "#" or target:find("://", 1, true) then return nil end
    local path = target:gsub("#.*$", ""):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end):gsub("^%.%./", ""):gsub("%.md$", ".pdf")
    local text = pandoc.utils.stringify(link.content)
    if text:gsub("%.md$", ".pdf") == path then return pandoc.Code(path) end
    local out = pandoc.List(link.content)
    out:extend({pandoc.Str(target:sub(1, 3) == "../" and "（開啟上一層資料夾的 " or "（開啟 "), pandoc.Code(path), pandoc.Str("）")})
    return out
end
