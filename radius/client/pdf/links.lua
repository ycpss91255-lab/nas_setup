function Link(link)
    if link.target:sub(1, 1) ~= "#" and not link.target:find("://", 1, true) then
        return link.content
    end
end
