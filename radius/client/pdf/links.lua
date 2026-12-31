function Link(link)
    if link.target:sub(1, 1) ~= "#" and not link.target:find("://", 1, true) then
        link.target = link.target:gsub("#.*$", ""):gsub("%.md$", ".pdf")
        return link
    end
end
