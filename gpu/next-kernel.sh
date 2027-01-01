next_kernel() {
    local file line choice="" version versions=()
    for file in "$ROOT/etc/default/grub" "$ROOT"/etc/default/grub.d/*.cfg; do
        [ -f "$file" ] || continue
        while IFS= read -r line || [ -n "$line" ]; do
            [[ "$line" =~ ^[[:space:]]*GRUB_DEFAULT= ]] && choice="${line%%#*}"
        done < "$file"
    done
    if [[ "$choice" =~ vmlinuz-([0-9][a-zA-Z0-9.+_~-]*) ]]; then
        echo "${BASH_REMATCH[1]}"
    elif [[ "$choice" =~ gnulinux-([0-9][a-zA-Z0-9.+_~-]*)-(advanced|recovery|simple)- ]]; then
        echo "${BASH_REMATCH[1]}"
    else
        for file in "$ROOT"/boot/vmlinuz-*; do
            [ -f "$file" ] || continue
            version="${file##*/vmlinuz-}"
            if [[ "$choice" == *"gnulinux-$version-"* ]]; then echo "$version"; return; fi
            versions+=("$version")
        done
        printf '%s\n' "${versions[@]}" | sort -V | tail -n1
    fi
}
