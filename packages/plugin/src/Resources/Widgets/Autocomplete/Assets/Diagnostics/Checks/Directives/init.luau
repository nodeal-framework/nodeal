--[[
    © 2026 Nodeal. All rights reserved.

    This source code is open-source and free for modification and use in your projects.
    However, you may not sell, sublicense, or distribute this framework (or 
    any rebranded version of it) as a standalone product.

    Any public use or redistribution of this module requires this header 
    to remain intact in the source code. For the complete license terms, 
    please visit: https://www.nodeal.dev/license
]]

--// Constants //--
local Resources = script.Parent.Parent.Parent.Parent.Parent.Parent

local Directives = require(Resources.Modules.Config.Directives)
local Config = require(Resources.Modules.Config)

local Severity = {
	Error = Enum.Severity.Error,
	Warning = Enum.Severity.Warning,
	Information = Enum.Severity.Information,
}

local Check = {}

-- Les conditions sont evaluees avec les valeurs vivantes de l'arbre. Les defauts du
-- scan servent de secours pour une cle qui vient d'etre ajoutee et n'a pas encore ete
-- indexee ; sans eux, la premiere frappe produirait une erreur de valeur inconnue.
local function collectValues(state: any, scanned: any): { [string]: any }
	local values = {}

	for _, declaration in scanned.declarations do
		if values[declaration.key] == nil then
			values[declaration.key] = declaration.default
		end
	end

	local tree = Config.getRoot()

	if not tree then
		return values
	end

	-- Les cles sont uniques dans l'arbre : les lire toutes couvre aussi bien les valeurs
	-- partagees que celles placees dans le dossier d'un module (dont le nom est nettoye).
	for name, value in tree:GetAttributes() do
		values[name] = value
	end

	for _, folder in tree:GetChildren() do
		for name, value in folder:GetAttributes() do
			values[name] = value
		end
	end

	return values
end

local function directiveStart(text: string): number
	return text:find("%-%-%s*#") or text:find("#") or 1
end

-- Retrouve la valeur vivante d'une cle, qu'elle soit partagee ou dans le dossier d'un
-- module. Cette verification couvre les conflits entre deux modules, que le scan d'un
-- source seul ne peut pas voir.
local function findValue(tree: any, key: string): any?
	local value = tree:GetAttribute(key)

	if value ~= nil then
		return value
	end

	for _, folder in tree:GetChildren() do
		local candidate = folder:GetAttribute(key)

		if candidate ~= nil then
			return candidate
		end
	end

	return nil
end

function Check.run(state: any): ()
	-- Avant la fin de l'indexation, une cle lue par une condition peut simplement ne pas
	-- etre encore connue : on attend que l'arbre soit complet.
	if not state.ready then
		return
	end

	local source = state.source

	if type(source) ~= "string" or source == "" then
		return
	end

	if
		not (
			source:find("#if", 1, true)
			or source:find("#else", 1, true)
			or source:find("#endif", 1, true)
			or source:find("#config", 1, true)
			or source:find("#generate", 1, true)
		)
	then
		return
	end

	local scanned = Directives.scan(source)
	local values = collectValues(state, scanned)
	local applied = Directives.apply(source, values)
	local seen: { [string]: boolean } = {}

	local function report(entry: any): ()
		local key = `{entry.code or ""}|{entry.line or 0}|{entry.message or ""}`

		if seen[key] then
			return
		end

		seen[key] = true

		local line = entry.line or 1
		local text = state.scanned.lines[line] or ""

		state.report(line, directiveStart(text), #text, {
			code = entry.code,
			message = entry.message,
			severity = Severity[entry.severity or "Warning"] or Enum.Severity.Warning,
		})
	end

	for _, entry in scanned.issues do
		report(entry)
	end

	for _, entry in applied.issues do
		report(entry)
	end

	local tree = Config.getRoot()

	if not tree then
		return
	end

	for _, declaration in scanned.declarations do
		local value = findValue(tree, declaration.key)

		if value ~= nil and type(value) ~= declaration.kind then
			report({
				code = "Nodeal.ConfigTypeMismatch",
				line = declaration.line,
				message = `'{declaration.key}' is declared as {declaration.kind} but the live configuration is a {type(value)}.`,
			})
		end
	end
end

return Check
