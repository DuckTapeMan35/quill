-- `(#quill-imported? @x)`: whether the dotted name `x` is in starts at something the file imports, as
-- `print` in `std.io.print` does and `x` in `point.x` doesn't. A query can't tell on its own.
local known = {}

local function names_of(root, source)
	local names = {}
	for item in root:iter_children() do
		local name, value = item:field("name")[1], item:field("value")[1]
		if name and value then
			local text = vim.treesitter.get_node_text(name, source)
			if item:type() == "import_declaration" then
				names[text] = true
			elseif item:type() == "alias_declaration" and text:match("^[%l_]") then
				-- `io = std.io;`
				local first = vim.treesitter.get_node_text(value, source):match("^[%w_]+")
				names[text] = names[first]
			end
		end
	end
	return names
end

local function imported(root, source)
	if type(source) ~= "number" then
		return names_of(root, source)
	end
	local tick = vim.api.nvim_buf_get_changedtick(source)
	if not known[source] or known[source].tick ~= tick then
		known[source] = { tick = tick, names = names_of(root, source) }
	end
	return known[source].names
end

vim.treesitter.query.add_predicate("quill-imported?", function(match, _, source, predicate)
	local node = match[predicate[2]]
	if type(node) == "table" then
		node = node[#node]
	end
	if not node then
		return false
	end
	local names = imported(node:tree():root(), source)
	local parent = node:parent()
	if parent and parent:type() == "field_expression" and parent:field("field")[1]:equal(node) then
		node = parent:field("value")[1]
	end
	while node:type() == "field_expression" do
		node = node:field("value")[1]
	end
	return node:type() == "identifier" and names[vim.treesitter.get_node_text(node, source)] == true
end, { force = true })
