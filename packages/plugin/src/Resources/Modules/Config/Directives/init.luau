--[[
    © 2026 Nodeal. All rights reserved.

    This source code is open-source and free for modification and use in your projects.
    However, you may not sell, sublicense, or distribute this framework (or 
    any rebranded version of it) as a standalone product.

    Any public use or redistribution of this module requires this header 
    to remain intact in the source code. For the complete license terms, 
    please visit: https://www.nodeal.dev/license
]]

-- Les directives de build. Deux responsabilites, et rien d'autre :
--   * scan : lire le source et declarer les cles de configuration ;
--   * apply : commenter/decommenter les branches inactives et recopier les valeurs
--     vivantes dans les declarations #config.
--
-- Aucun etat n'est stocke ailleurs que dans le source : une branche inactive est une
-- branche commentee. Reappliquer la meme configuration ne change donc rien, et il suffit
-- de retirer le marqueur pour retrouver le code d'origine, a l'octet pres.

local Directives = {}

export type Declaration = {
	key: string,
	kind: string,
	default: any,
	origin: ("config" | "condition")?,
	line: number?,
}

export type Issue = {
	code: string,
	message: string,
	severity: ("Error" | "Warning" | "Information")?,
	line: number?,
	module: string?,
}

export type ScanResult = {
	declarations: { Declaration },
	branches: { string },
	issues: { Issue },
}

export type ApplyResult = {
	source: string?,
	changed: boolean,
	issues: { Issue },
}

--// Constants //--
-- Seul marqueur que Nodeal pose et retire. Il ne peut pas entrer en collision avec un
-- commentaire ecrit a la main puisqu'il n'est jamais interprete en dehors d'un bloc.
local MARKER = "--|"

-- Types d'attributs que #config peut reconstruire depuis un litteral Luau. Les autres
-- annotations sont refusees : stocker silencieusement une string ferait croire que le
-- type est respecte alors que le defaut ne peut pas etre relu tel quel.
local SUPPORTED_KINDS: { [string]: boolean } = {
	boolean = true,
	number = true,
	string = true,
}

local KEYWORDS: { [string]: boolean } = {
	["and"] = true,
	["or"] = true,
	["not"] = true,
	["true"] = true,
	["false"] = true,
	["nil"] = true,
}

--// Utilities //--
local function trim(text: string): string
	return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function issue(result: { Issue }, code: string, severity: string, line: number, message: string): ()
	table.insert(result, {
		code = code,
		severity = severity,
		line = line,
		message = message,
	})
end

-- Memes sequences que celles produites par quoteString, pour qu'une valeur ecrite
-- dans le source soit relue a l'identique. Les autres sequences restent telles quelles :
-- on ne veut pas modifier un litteral dont on ne maitrise pas l'echappement.
local function unescapeString(text: string): string
	return (text:gsub("\\(.)", function(char: string): string
		if char == "\\" then
			return "\\"
		elseif char == '"' then
			return '"'
		elseif char == "'" then
			return "'"
		elseif char == "n" then
			return "\n"
		elseif char == "r" then
			return "\r"
		elseif char == "t" then
			return "\t"
		end

		return "\\" .. char
	end))
end

local function parseLiteral(text: string): (any, string?)
	local value = trim(text)

	if value == "true" then
		return true, "boolean"
	end

	if value == "false" then
		return false, "boolean"
	end

	local number = tonumber(value)

	if number ~= nil then
		return number, "number"
	end

	local quote = value:sub(1, 1)

	if (quote == '"' or quote == "'" or quote == "`") and #value >= 2 and value:sub(-1) == quote then
		return unescapeString(value:sub(2, -2)), "string"
	end

	return nil, nil
end

local function isDirective(line: string): (string?, string?)
	return line:match("^%s*%-%-%s*#([%a_][%w_]*)%s*(.-)%s*$")
end

-- Long commentaire ou longue chaine : les deux forment une zone ou rien n'est du code.
-- Les chaines courtes sont neutralisees avant l'analyse pour ne pas confondre leurs
-- crochets avec une longue chaine.
local function regionLevel(line: string): string?
	local scrubbed = line:gsub('"[^"]*"', '""'):gsub("'[^']*'", "''")
	local dash = scrubbed:find("--", 1, true)
	local start: number? = nil
	local level: string? = nil
	local index = 1

	while true do
		local found = scrubbed:find("[", index, true)

		if not found then
			break
		end

		local match = scrubbed:match("^%[(=*)%[", found)

		if match then
			start = found
			level = match
			break
		end

		index = found + 1
	end

	if not start or not level then
		return nil
	end

	-- Un commentaire de ligne precede le crochet : seul un commentaire de bloc ouvre
	-- une zone, un simple `-- texte [[` reste du texte.
	if dash and dash < start then
		local match = scrubbed:sub(dash + 2):match("^%[(=*)%[")

		if not match then
			return nil
		end

		level = match
		start = dash + 2
	end

	local close = "]" .. level .. "]"

	if scrubbed:find(close, start + #level + 2, true) then
		return nil
	end

	return level
end

local function isMarked(body: string): boolean
	return body:sub(1, #MARKER) == MARKER
end

local function mark(body: string): string
	return MARKER .. " " .. body
end

local function unmark(body: string): string
	local rest = body:sub(#MARKER + 1)

	if rest:sub(1, 1) == " " then
		rest = rest:sub(2)
	end

	return rest
end

-- Une ligne marquee represente du code, pas un commentaire : pour retrouver les zones
-- (longue chaine, commentaire de bloc) on analyse la ligne d'origine, sans le marqueur.
-- Sans cela, une longue chaine desactivee ne serait plus reconnue et son contenu
-- ressemblerait a du code au passage suivant.
local function logical(line: string): string
	local indent = line:match("^%s*") or ""
	local body = line:sub(#indent + 1)

	if isMarked(body) then
		return indent .. unmark(body)
	end

	return line
end

--// Conditions //--
-- Les chaines sont neutralisees avant l'extraction : un mot dans "Server" n'est pas une
-- variable. Un nom qualifie (Config.Debug) est ignore : une condition doit rester une
-- comparaison de cles simples.
local function identifiers(expression: string): { string }
	local scrubbed = expression
		:gsub('"[^"]*"', '""')
		:gsub("'[^']*'", "''")
		:gsub("`[^`]*`", "``")

	local seen: { [string]: boolean } = {}
	local found: { string } = {}
	local index = 1

	while index <= #scrubbed do
		local start, stop = scrubbed:find("[%a_][%w_]*", index)

		if not start then
			break
		end

		local before = scrubbed:sub(start - 1, start - 1)
		local after = scrubbed:sub(stop + 1, stop + 1)
		local name = scrubbed:sub(start, stop)
		index = stop + 1

		if before == "." or after == "." then
			continue
		end

		if KEYWORDS[name] or seen[name] then
			continue
		end

		seen[name] = true
		table.insert(found, name)
	end

	return found
end

-- Deduit le type et le defaut d'un identifiant depuis la premiere comparaison litterale.
-- Sans indice, un drapeau est un booleen faux.
local function infer(expression: string, name: string): (string, any)
	local right = name .. '%s*[=~]=%s*'
	local left = '%s*[=~]=%s*' .. name

	local quoted = expression:match(right .. '\"([^\"]*)\"')
		or expression:match('\"([^\"]*)\"' .. left)
		or expression:match(right .. "'([^']*)'")
		or expression:match("'([^']*)'" .. left)

	if quoted ~= nil then
		return "string", quoted
	end

	local number = expression:match(right .. "(%-?%d+%.?%d*)")
		or expression:match("(%-?%d+%.?%d*)" .. left)
		or expression:match(name .. "%s*[<>]=?%s*(%-?%d+%.?%d*)")
		or expression:match("(%-?%d+%.?%d*)%s*[<>]=?%s*" .. name)

	if number ~= nil then
		return "number", tonumber(number) or 0
	end

	local boolean = expression:match(right .. "(true|false)") or expression:match("(true|false)" .. left)

	if boolean ~= nil then
		return "boolean", boolean == "true"
	end

	return "boolean", false
end

--// Scan //--
type ParsedDeclaration = {
	name: string,
	annotation: string?,
	literal: string,
	literalStart: number,
	literalStop: number,
}

-- Les positions du litteral sont conservees : une valeur modifiee dans l'arbre doit
-- remplacer exactement ces octets, sans toucher aux espaces ni aux tabulations.
local function parseDeclaration(code: string): ParsedDeclaration?
	local name, annotation, start, literal, stop = code:match("^%s*local%s+([%w_]+)%s*:%s*([%w_%.]+)%s*=%s*()(.-)()%s*$")

	if not name then
		name, start, literal, stop = code:match("^%s*local%s+([%w_]+)%s*=%s*()(.-)()%s*$")
		annotation = nil
	end

	if not name then
		return nil
	end

	return {
		name = name,
		annotation = annotation,
		literal = literal,
		literalStart = start,
		literalStop = stop,
	}
end

local function configLine(line: string): (ParsedDeclaration?, string?, string?)
	local declaration, rawKey, trailing = line:match("^(.-)%-%-%s*#config%s*([%w_]*)(.*)$")

	if not declaration then
		return nil, nil, nil
	end

	return parseDeclaration(declaration), rawKey, trailing
end

local function readDeclaration(parsed: ParsedDeclaration, rawKey: string, lineIndex: number, result: ScanResult): ()
	local value, literalKind = parseLiteral(parsed.literal)

	if literalKind == nil then
		issue(result.issues, "Nodeal.ConfigDeclaration", "Error", lineIndex, `'{trim(parsed.literal)}' n'est pas une valeur litterale : la configuration a besoin d'un defaut restaurable.`)
		return
	end

	local key = trim(rawKey)

	if key == "" then
		key = parsed.name
	end

	if not key:match("^[%a_][%w_]*$") then
		issue(result.issues, "Nodeal.ConfigDeclaration", "Error", lineIndex, `'{key}' n'est pas un nom de configuration valide.`)
		return
	end

	local kind = "string"

	if parsed.annotation then
		if not SUPPORTED_KINDS[parsed.annotation] then
			issue(result.issues, "Nodeal.ConfigUnsupportedType", "Error", lineIndex, `Type '{parsed.annotation}' non supporte pour '{key}' : utilise boolean, number ou string.`)
			return
		end

		if parsed.annotation ~= literalKind then
			issue(result.issues, "Nodeal.ConfigTypeMismatch", "Error", lineIndex, `'{key}' est annote {parsed.annotation} mais son defaut est un {literalKind}.`)
			return
		end

		kind = parsed.annotation
	end

	-- Sans annotation, tout est stocke en texte : on peut y mettre ce qu'on veut.
	if kind == "string" and literalKind ~= "string" then
		value = tostring(value)
	end

	table.insert(result.declarations, {
		key = key,
		kind = kind,
		default = value,
		origin = "config",
		line = lineIndex,
	})
end

local function readCondition(expression: string, lineIndex: number, result: ScanResult): ()
	if trim(expression) == "" then
		issue(result.issues, "Nodeal.ConfigCondition", "Error", lineIndex, "Condition vide.")
		return
	end

	for _, name in identifiers(expression) do
		local kind, default = infer(expression, name)

		table.insert(result.declarations, {
			key = name,
			kind = kind,
			default = default,
			origin = "condition",
			line = lineIndex,
		})
	end
end

function Directives.scan(source: string): ScanResult
	local result: ScanResult = {
		declarations = {},
		branches = {},
		issues = {},
	}

	if type(source) ~= "string" or source == "" then
		return result
	end

	-- Passe rapide : la quasi-totalite des modules n'a aucune directive.
	if not (source:find("#if", 1, true) or source:find("#else", 1, true) or source:find("#endif", 1, true) or source:find("#config", 1, true)) then
		return result
	end

	local lineIndex = 0
	local region: string? = nil
	local start = 1

	while start <= #source do
		local stop = source:find("\n", start, true)
		local line: string

		if stop then
			line = source:sub(start, stop - 1)
			start = stop + 1
		else
			line = source:sub(start)
			start = #source + 1
		end

		if line:sub(-1) == "\r" then
			line = line:sub(1, -2)
		end

		lineIndex += 1

		local code = logical(line)

		-- Un commentaire de bloc ou une longue chaine est du texte : rien dedans n'est lu.
		if region then
			if code:find("]" .. region .. "]", 1, true) then
				region = nil
			end

			continue
		end

		region = regionLevel(code)

		if region then
			continue
		end

		local name, rest = isDirective(line)

		if name == "if" or name == "elseif" then
			readCondition(rest, lineIndex, result)
		end

		-- La structure des branches compte autant que les declarations : changer un seuil
		-- ou une negation doit reevaluer les marqueurs meme si les cles sont identiques.
		if name == "if" or name == "elseif" or name == "else" or name == "endif" then
			table.insert(result.branches, trim(code))
		end

		if code:find("#config", 1, true) then
			-- Le texte apres la cle est soit vide, soit un commentaire de ligne ou de bloc.
			-- Sans ce decoupage, ajouter une explication apres la cle faisait disparaitre la
			-- declaration sans le moindre message.
			local parsed, rawKey, trailing = configLine(code)

			if rawKey then
				if trailing and (trailing:match("^%s*$") or trailing:match("^%s*%-%-")) then
					if parsed then
						readDeclaration(parsed, rawKey, lineIndex, result)
					else
						issue(result.issues, "Nodeal.ConfigDeclaration", "Error", lineIndex, "Une directive #config doit suivre une declaration locale avec une valeur litterale.")
					end
				else
					issue(result.issues, "Nodeal.ConfigDeclaration", "Error", lineIndex, "La directive #config doit finir la ligne ou etre suivie d'un commentaire.")
				end
			end
		end
	end

	return result
end

--// Evaluate //--
type Values = { [string]: any }
type Token = { kind: string, value: any? }

local function tokenize(text: string): { Token }?
	local tokens: { Token } = {}
	local index = 1

	while index <= #text do
		local byte = text:sub(index, index)

		if byte:match("%s") then
			index += 1
			continue
		end

		local quote = text:sub(index, index)

		if quote == '"' or quote == "'" then
			local closing = text:find(quote, index + 1, true)

			if not closing then
				return nil
			end

			table.insert(tokens, { kind = "value", value = text:sub(index + 1, closing - 1) })
			index = closing + 1
			continue
		end

		local number = text:match("^%-?%d+%.?%d*", index)

		if number then
			table.insert(tokens, { kind = "value", value = tonumber(number) })
			index += #number
			continue
		end

		local name = text:match("^[%a_][%w_]*", index)

		if name then
			if name == "and" or name == "or" or name == "not" then
				table.insert(tokens, { kind = name })
			elseif name == "true" or name == "false" then
				table.insert(tokens, { kind = "value", value = name == "true" })
			elseif name == "nil" then
				table.insert(tokens, { kind = "value", value = nil })
			else
				table.insert(tokens, { kind = "identifier", value = name })
			end

			index += #name
			continue
		end

		local pair = text:match("^[=~<>]=?", index)

		if pair == "==" or pair == "~=" or pair == "<=" or pair == ">=" or pair == "<" or pair == ">" then
			table.insert(tokens, { kind = "operator", value = pair })
			index += #pair
			continue
		end

		if byte == "(" or byte == ")" then
			table.insert(tokens, { kind = byte })
			index += 1
			continue
		end

		return nil
	end

	return tokens
end

local function compare(left: any, operator: string, right: any): (boolean?, string?)
	if operator == "==" then
		return left == right
	end

	if operator == "~=" then
		return left ~= right
	end

	if type(left) ~= "number" or type(right) ~= "number" then
		return nil, `'{operator}' demande deux nombres.`
	end

	if operator == "<" then
		return left < right
	end

	if operator == "<=" then
		return left <= right
	end

	if operator == ">" then
		return left > right
	end

	return left >= right
end

-- Parseur descendant volontairement minimal : aucun loadstring, aucune expression Luau
-- arbitraire. Une condition doit rester une comparaison de constantes.
local function evaluate(expression: string, values: Values): (boolean?, string?)
	local tokens = tokenize(expression)

	if not tokens or #tokens == 0 then
		return nil, "Condition illisible."
	end

	local cursor = 1
	local failure: string? = nil
	local parseExpression: () -> any

	local function peek(): string?
		local token = tokens[cursor]
		return token and token.kind or nil
	end

	local function parsePrimary(): any
		local token = tokens[cursor]

		if not token then
			failure = "Condition incomplete."
			return nil
		end

		if token.kind == "value" then
			cursor += 1
			return token.value
		end

		if token.kind == "identifier" then
			cursor += 1

			local value = values[token.value]

			if value == nil then
				failure = `'{token.value}' n'est declare dans aucune configuration.`
				return nil
			end

			return value
		end

		if token.kind == "(" then
			cursor += 1
			local value = parseExpression()

			if peek() ~= ")" then
				failure = "Parenthese non fermee."
				return nil
			end

			cursor += 1
			return value
		end

		failure = `'{tostring(token.value or token.kind)}' n'est pas une valeur constante.`
		return nil
	end

	local function parseComparison(): any
		local left = parsePrimary()

		if failure then
			return nil
		end

		local token = tokens[cursor]

		if not token or token.kind ~= "operator" then
			return left
		end

		cursor += 1
		local right = parsePrimary()

		if failure then
			return nil
		end

		local result, err = compare(left, token.value, right)

		if result == nil then
			failure = err
			return nil
		end

		return result
	end

	local function parseNot(): any
		if peek() == "not" then
			cursor += 1
			local value = parseNot()

			if failure then
				return nil
			end

			if type(value) ~= "boolean" then
				failure = "'not' demande un booleen."
				return nil
			end

			return not value
		end

		return parseComparison()
	end

	local function parseAnd(): any
		local value = parseNot()

		while peek() == "and" do
			cursor += 1
			local right = parseNot()

			if failure then
				return nil
			end

			if type(value) ~= "boolean" or type(right) ~= "boolean" then
				failure = "'and' demande deux booleens."
				return nil
			end

			value = value and right
		end

		return value
	end

	parseExpression = function(): any
		local value = parseAnd()

		while peek() == "or" do
			cursor += 1
			local right = parseAnd()

			if failure then
				return nil
			end

			if type(value) ~= "boolean" or type(right) ~= "boolean" then
				failure = "'or' demande deux booleens."
				return nil
			end

			value = value or right
		end

		return value
	end

	local value = parseExpression()

	if failure then
		return nil, failure
	end

	if cursor <= #tokens then
		return nil, "Condition mal terminee."
	end

	if type(value) ~= "boolean" then
		return nil, "Une condition doit valoir true ou false."
	end

	return value
end

--// Apply //--
-- Decoupe en conservant les lignes vides et la fin de ligne de chaque ligne. Un fichier
-- mixte (LF et CRLF) doit ressortir a l'identique : normaliser les fins de ligne ferait
-- osciller le source entre deux formes a chaque passe.
local function splitLines(source: string): ({ string }, { string })
	local lines: { string } = {}
	local endings: { string } = {}
	local start = 1

	while start <= #source do
		local stop = source:find("\n", start, true)

		if not stop then
			table.insert(lines, source:sub(start))
			table.insert(endings, "")
			break
		end

		local line = source:sub(start, stop - 1)
		local ending = "\n"

		if line:sub(-1) == "\r" then
			line = line:sub(1, -2)
			ending = "\r\n"
		end

		table.insert(lines, line)
		table.insert(endings, ending)
		start = stop + 1
	end

	return lines, endings
end

local function joinLines(lines: { string }, endings: { string }): string
	local pieces: { string } = {}

	for index, line in lines do
		pieces[index] = line .. endings[index]
	end

	return table.concat(pieces)
end

-- Vrai si le source porte encore au moins un marqueur : permet de nettoyer un module
-- dont toutes les directives ont ete retirees.
function Directives.hasMarkers(source: string): boolean
	if type(source) ~= "string" or source == "" then
		return false
	end

	if not source:find(MARKER, 1, true) then
		return false
	end

	for line in source:gmatch("[^\r\n]+") do
		if line:match("^%s*%-%-|%s") then
			return true
		end
	end

	return false
end

-- Le style de guillemet du source est conserve quand il est simple. Une valeur qui
-- contient le guillemet courant est echappee pour rester un litteral valide.
local function quoteString(value: string, style: string?): string
	local quote = style

	if quote ~= "'" and quote ~= '"' then
		quote = '"'
	end

	local escaped = value
		:gsub("\\", "\\\\")
		:gsub(quote == '"' and '"' or "'", "\\" .. quote)
		:gsub("\n", "\\n")
		:gsub("\r", "\\r")
		:gsub("\t", "\\t")

	return quote .. escaped .. quote
end

local function serialize(value: any, kind: string, current: string): string?
	if kind == "boolean" then
		return typeof(value) == "boolean" and (value and "true" or "false") or nil
	end

	if kind == "number" then
		if typeof(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then
			return nil
		end

		return tostring(value)
	end

	if kind == "string" then
		return typeof(value) == "string" and quoteString(value, current:sub(1, 1)) or nil
	end

	return nil
end

-- Remplace uniquement le litteral du #config. Tout ce qui l'entoure (indentation,
-- espaces, tabulations, commentaire de fin de ligne) reste identique a l'octet pres.
-- `preserve` protege les cles qu'un utilisateur est en train d'editer : la valeur sert
-- aux conditions, mais son litteral n'est pas reecrit pendant cette passe.
local function rewriteValue(line: string, values: Values, preserve: { [string]: boolean }?): (string?, boolean)
	local parsed, rawKey, trailing = configLine(line)

	if not parsed or not rawKey or not trailing then
		return nil, false
	end

	if not (trailing:match("^%s*$") or trailing:match("^%s*%-%-")) then
		return nil, false
	end

	local current, literalKind = parseLiteral(parsed.literal)

	if literalKind == nil then
		return line, false
	end

	local key = trim(rawKey)

	if key == "" then
		key = parsed.name
	end

	if preserve and preserve[key] then
		return line, false
	end

	local live = values[key]

	if live == nil then
		return line, false
	end

	local kind = parsed.annotation or "string"

	if not SUPPORTED_KINDS[kind] then
		return line, false
	end

	-- Une annotation qui ne correspond pas au litteral est deja signalee par scan :
	-- on ne reecrit pas une ligne dont le type est incoherent.
	if parsed.annotation and parsed.annotation ~= literalKind then
		return line, false
	end

	local normalized = current

	if kind == "string" and literalKind ~= "string" then
		normalized = tostring(current)
	end

	if typeof(live) ~= kind or live == normalized then
		return line, false
	end

	local written = serialize(live, kind, parsed.literal)

	if not written then
		return line, false
	end

	return line:sub(1, parsed.literalStart - 1) .. written .. line:sub(parsed.literalStop), true
end

-- Commente ce qui ne s'applique pas, decommente ce qui s'applique a nouveau. Les lignes
-- de directive ne sont jamais touchees : elles restent lisibles et l'arbre reste parsable
-- meme quand un bloc entier est inactif.
function Directives.apply(source: string, values: Values, preserve: { [string]: boolean }?): ApplyResult
	local result: ApplyResult = {
		source = nil,
		changed = false,
		issues = {},
	}

	if type(source) ~= "string" or source == "" then
		return result
	end

	local lines, endings = splitLines(source)
	local output: { string } = {}
	local stack: { { parent: boolean, active: boolean, taken: boolean } } = {}
	local active = true
	local changed = false
	local region: string? = nil
	local regionInert = false
	local broken = false

	for index, raw in ipairs(lines) do
		local indent, body = raw:match("^(%s*)(.*)$")

		indent = indent or ""
		body = body or raw

		-- Commentaire de bloc ou longue chaine : rien dedans n'est interprete. Les lignes
		-- sont quand meme marquees si la branche est inactive, sinon une longue chaine
		-- resterait active au milieu d'un bloc commente. Un commentaire de bloc, lui, est
		-- deja inerte : le marquer casserait sa fermeture.
		local inRegion = region ~= nil
		local code = logical(body)

		if region then
			if code:find("]" .. region .. "]", 1, true) then
				region = nil
			end
		else
			region = regionLevel(code)
			inRegion = region ~= nil

			if inRegion then
				regionInert = body:sub(1, 2) == "--" and not isMarked(body)
			end
		end

		local name, rest = nil, nil

		if not inRegion then
			-- Une declaration #config reste toujours active : c'est elle qui decrit la cle.
			-- On en profite pour recopier la valeur vivante dans le source, en ne touchant
			-- qu'au litteral.
			if not isMarked(body) and raw:find("#config", 1, true) then
				local rewritten, touched = rewriteValue(raw, values, preserve)

				if rewritten then
					table.insert(output, rewritten)
					changed = changed or touched
					continue
				end
			end

			name, rest = isDirective(body)
		end

		if name then
			if name == "if" then
				local parent = active
				local satisfied = false

				if parent then
					local value, err = evaluate(rest, values)

					if value == nil then
						issue(result.issues, "Nodeal.ConfigCondition", "Error", index, err or "Condition invalide.")
						broken = true
					else
						satisfied = value
					end
				end

				table.insert(stack, {
					parent = parent,
					active = parent and satisfied,
					taken = (not parent) or satisfied,
				})

				active = parent and satisfied
				table.insert(output, raw)
				continue
			end

			if name == "elseif" or name == "else" then
				local current = stack[#stack]

				if not current then
					issue(result.issues, "Nodeal.StrayDirective", "Error", index, `#{name} sans #if.`)
					broken = true
					table.insert(output, raw)
					continue
				end

				local satisfied = false

				if not current.taken and current.parent then
					if name == "else" then
						satisfied = true
					else
						local value, err = evaluate(rest, values)

						if value == nil then
							issue(result.issues, "Nodeal.ConfigCondition", "Error", index, err or "Condition invalide.")
							broken = true
						else
							satisfied = value
						end
					end
				end

				current.active = (not current.taken) and current.parent and satisfied
				current.taken = current.taken or current.active
				active = current.active
				table.insert(output, raw)
				continue
			end

			if name == "endif" then
				if #stack == 0 then
					issue(result.issues, "Nodeal.StrayDirective", "Error", index, "#endif sans #if.")
					broken = true
					table.insert(output, raw)
					continue
				end

				table.remove(stack)
				active = #stack == 0 or stack[#stack].active
				table.insert(output, raw)
				continue
			end

			-- Directive inconnue : on la laisse intacte.
			table.insert(output, raw)
			continue
		end

		if active then
			if isMarked(body) and not (inRegion and regionInert) then
				table.insert(output, indent .. unmark(body))
				changed = true
			else
				table.insert(output, raw)
			end
		elseif not isMarked(body) and trim(body) ~= "" and body:sub(1, 2) ~= "--" and not (inRegion and regionInert) then
			-- Un commentaire est deja inactif : le marquer donnerait `--| -- ...` sans rien
			-- changer au comportement. Le code, lui, doit etre neutralise.
			table.insert(output, indent .. mark(body))
			changed = true
		else
			table.insert(output, raw)
		end
	end

	if #stack > 0 then
		issue(result.issues, "Nodeal.UnclosedDirective", "Error", #lines, "#if sans #endif.")
		broken = true
	end

	-- Un arbre mal forme ne doit jamais produire d'ecriture : on prefere ne rien faire.
	if broken then
		result.changed = false
		return result
	end

	result.changed = changed
	result.source = changed and joinLines(output, endings) or nil

	return result
end

return Directives
