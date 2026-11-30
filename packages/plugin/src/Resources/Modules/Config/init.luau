--[[
    © 2026 Nodeal. All rights reserved.

    This source code is open-source and free for modification and use in your projects.
    However, you may not sell, sublicense, or distribute this framework (or 
    any rebranded version of it) as a standalone product.

    Any public use or redistribution of this module requires this header 
    to remain intact in the source code. For the complete license terms, 
    please visit: https://www.nodeal.dev/license
]]

-- L'arbre de configuration vit dans ServerStorage et n'appartient qu'a Nodeal :
--   Nodeal (RayValue)
--     Configurations (Configuration)   <- attributs partages
--       <Module> (Configuration)       <- attributs du module
--
-- L'attribut et le litteral `#config` sont deux vues de la meme valeur. Modifier l'un
-- met l'autre a jour : un litteral edite devient une nouvelle valeur, puis toutes les
-- declarations de la cle sont alignees. Un defaut sans edition ne sert qu'a creer
-- l'attribut manquant.

local ServerStorage = game:GetService("ServerStorage")
local ChangeHistoryService = game:GetService("ChangeHistoryService")
local ScriptEditorService = game:GetService("ScriptEditorService")
local RunService = game:GetService("RunService")
local HttpService = game:GetService("HttpService")

local Directives = require(script.Directives)
local Generate = require(script.Generate)

-- HttpService est passe au generateur : le module Generate reste sans dependance
-- directe a `game`, ce qui permet de le tester hors Studio.
local function generateValue(spec: Directives.GenerateSpec): any
	return Generate.value(spec, HttpService)
end

--// Types //--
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

--// Constants //--
local ROOT_NAME = "Nodeal"
local TREE_NAME = "Configurations"

-- Meme classe que le Packager : la racine peut donc apparaitre avant ou apres lui
-- sans que l'ordre d'initialisation ne change quoi que ce soit.
local ROOT_CLASS = "RayValue"
local TREE_CLASS = "Configuration"

-- Types d'attributs produits par #config. `typeof` renvoie exactement ces trois noms,
-- ce qui permet de detecter un changement de type sans table de correspondance.
local SUPPORTED_KINDS: { [string]: boolean } = {
	boolean = true,
	number = true,
	string = true,
}

--// State //--
type Entry = { declaration: Declaration, module: ModuleScript }
type Bucket = { [string]: Entry }
type Desired = {
	shared: Bucket,
	modules: { [string]: Bucket },
}
type Located = { owner: Instance, value: any }

local Config = {}

local observed: { [ModuleScript]: { [string]: Declaration } } = {}
local shapes: { [ModuleScript]: string } = {}
local names: { [ModuleScript]: string } = {}
local leftovers: { [ModuleScript]: boolean } = {}
local reported: { [string]: boolean } = {}

-- Signature des lignes #generate d'un module. Ces declarations ne creent aucun
-- attribut : elles sont suivies uniquement pour savoir quand le source doit etre
-- rempli. La signature inclut `needsValue` pour detecter la suppression d'un litteral.
local generators: { [ModuleScript]: string } = {}

-- Modules qui doivent recevoir une nouvelle valeur au parsing initial. Une valeur
-- generee pendant la session suivante n'est ecrite que si le litteral manque.
local startupPending: { [ModuleScript]: boolean } = {}

-- Passe de reconciliation en cours : les attributs qu'elle ecrit ne doivent pas
-- reprogrammer une autre passe, sinon chaque ecriture relance la suivante.
local updating = false

-- Une passe peut modifier des sources et donc rendre la main : une seconde passe ne doit
-- pas demarrer au milieu de la premiere et reecrire les memes documents en parallele.
local flushing = false

-- Tant que l'indexation initiale n'est pas finie, on cree les cles mais on ne supprime
-- rien : un module pas encore lu pourrait etre le seul a demander une cle existante.
local settled = false
local scheduled = false
local schedule: () -> ()
local watchRunState: () -> ()

-- Une passe demandee pendant une session de jeu est rejouee a l'arret : les ecritures
-- sont interdites tant que le jeu tourne, mais la demande ne doit pas etre perdue.
local runPending = false
local runWatcher = false

local watched: Instance? = nil
local watchers: { RBXScriptConnection } = {}
local attributeWatchers: { [Instance]: RBXScriptConnection } = {}

-- Valeurs que Nodeal vient d'ecrire. `AttributeChanged` peut etre differe par Studio :
-- sans cette trace, nos propres ecritures ressemblent a des modifications utilisateur et
-- relancent une passe, qui reecrit, etc.
local REMOVED = {}
local selfWrites: { [Instance]: { [string]: any } } = {}

-- Garde-fou contre une source qui oscille entre deux formes : on memorise la derniere
-- signature ecrite pour ne pas relancer la meme edition en boucle.
type SourceWriteState = {
	signature: string,
	at: number,
	count: number,
	warned: boolean,
}

local sourceWrites: { [ModuleScript]: SourceWriteState } = {}

-- Valeurs editees directement dans un litteral `#config`. La prochaine passe les ecrit
-- dans les attributs avant de reecrire les autres modules, ce qui rend le source et la
-- configuration synchronises dans les deux sens.
type PendingEdit = {
	kind: string,
	value: any,
	module: ModuleScript,
}

local pendingEdits: { [string]: PendingEdit } = {}

type Edits = { [string]: PendingEdit }
type Preserved = { [ModuleScript]: { [string]: boolean } }

local issueHandler: ((issue: Issue) -> ())? = nil

--// Utilities //--
-- Les problemes de directive sont affiches par l'analyse de script de Studio, avec un
-- soulignement sur la ligne fautive. Seuls les problemes propres au plugin (lecture,
-- ecriture, boucle) restent dans la sortie classique.
local RUNTIME_ISSUES: { [string]: boolean } = {
	["Nodeal.SourceRead"] = true,
	["Nodeal.SourceWrite"] = true,
	["Nodeal.SourceLoop"] = true,
	["Nodeal.ConfigWrite"] = true,
	["Nodeal.GenerateMissing"] = true,
	["Nodeal.GenerateValue"] = true,
}

local function report(issue: Issue): ()
	if issueHandler then
		issueHandler(issue)
		return
	end

	if not RUNTIME_ISSUES[issue.code] then
		return
	end

	local location = issue.module and ` ({issue.module})` or ""
	local position = issue.line and `:{issue.line}` or ""
	local line = `[Nodeal] {issue.code}{location}{position}: {issue.message}`

	if issue.severity == "Information" then
		print(line)
	else
		warn(line)
	end
end

-- Une meme erreur revient a chaque frappe : on ne la signale qu'une fois.
local function reportOnce(issue: Issue): ()
	local key = `{issue.module or ""}|{issue.code}|{issue.line or 0}|{issue.message}`

	if reported[key] then
		return
	end

	reported[key] = true
	report(issue)
end

local function noteWrite(owner: Instance, key: string, value: any): ()
	local record = selfWrites[owner]

	if not record then
		record = {}
		selfWrites[owner] = record
	end

	record[key] = if value == nil then REMOVED else value
end

-- Vrai si l'evenement correspond exactement a une valeur ecrite par Nodeal. Dans ce cas
-- il ne represente aucun changement utilisateur et ne doit pas relancer une passe.
local function isOwnWrite(owner: Instance, key: string): boolean
	local record = selfWrites[owner]

	if not record then
		return false
	end

	local expected = record[key]

	if expected == nil then
		return false
	end

	local current = owner:GetAttribute(key)

	if expected == REMOVED then
		if current ~= nil then
			record[key] = nil

			if next(record) == nil then
				selfWrites[owner] = nil
			end

			return false
		end
	elseif current ~= expected then
		-- Une vraie modification utilisateur remplace notre trace : la garder ferait
		-- ignorer un retour ulterieur a la meme valeur.
		record[key] = nil

		if next(record) == nil then
			selfWrites[owner] = nil
		end

		return false
	end

	record[key] = nil

	if next(record) == nil then
		selfWrites[owner] = nil
	end

	return true
end

-- Un nom de module peut contenir des espaces : on le rend utilisable comme nom d'instance.
local function sanitize(name: string): string
	local cleaned = name:gsub("[^%w_%.]", "_")

	if cleaned == "" then
		cleaned = "Module"
	end

	if cleaned:match("^%d") then
		cleaned = "_" .. cleaned
	end

	return cleaned
end

local function findRoot(): Instance?
	return ServerStorage:FindFirstChild(ROOT_NAME)
end

local function ensure(parent: Instance, name: string, className: string): Instance
	local found = parent:FindFirstChild(name)

	if found then
		return found
	end

	found = Instance.new(className)
	found.Name = name
	found.Parent = parent

	return found
end

--// Collection //--
-- Une cle n'existe qu'une fois dans l'arbre. Une declaration #config gagne toujours sur
-- l'inference d'une condition, et une cle vue par plusieurs modules remonte a la racine.
local function collect(): (Desired, { Issue })
	local byKey: { [string]: { Entry } } = {}
	local nameCount: { [string]: number } = {}
	local stale: { ModuleScript } = {}

	for module, declarations in observed do
		if not module.Parent then
			table.insert(stale, module)
			continue
		end

		nameCount[module.Name] = (nameCount[module.Name] or 0) + 1

		for _, declaration in declarations do
			local list = byKey[declaration.key]

			if not list then
				list = {}
				byKey[declaration.key] = list
			end

			table.insert(list, { declaration = declaration, module = module })
		end
	end

	for _, module in stale do
		observed[module] = nil
		names[module] = nil
	end

	local desired: Desired = {
		shared = {},
		modules = {},
	}
	local issues: { Issue } = {}

	for key, list in byKey do
		table.sort(list, function(left, right)
			return left.module:GetFullName() < right.module:GetFullName()
		end)

		local chosen = list[1]

		for _, entry in list do
			if chosen.declaration.origin ~= "config" and entry.declaration.origin == "config" then
				chosen = entry
			end
		end

		for _, entry in list do
			if entry.declaration.kind ~= chosen.declaration.kind then
				table.insert(issues, {
					code = "Nodeal.ConfigTypeMismatch",
					severity = "Error",
					line = entry.declaration.line,
					module = entry.module:GetFullName(),
					message = `'{key}' is declared as {chosen.declaration.kind} by {chosen.module:GetFullName()} and as {entry.declaration.kind} here.`,
				})
			end
		end

		-- Une cle utilisee par un seul module peut vivre dans son dossier, qu'elle vienne
		-- d'un #config ou d'une condition. Des qu'un autre module la lit, elle devient
		-- partagee : les deux types de declaration suivent donc le meme placement.
		local scoped = true

		for _, entry in list do
			if entry.module ~= chosen.module then
				scoped = false
				break
			end
		end

		if scoped then
			local module = chosen.module
			local scope = sanitize(module.Name)

			if (nameCount[module.Name] or 0) > 1 then
				local parent = module.Parent
				scope = sanitize(`{parent and parent.Name or "Root"}.{module.Name}`)
			end

			local bucket = desired.modules[scope]

			if not bucket then
				bucket = {}
				desired.modules[scope] = bucket
			end

			bucket[key] = chosen
		else
			desired.shared[key] = chosen
		end
	end

	return desired, issues
end

--// Attributes //--
-- Cherche la premiere valeur du type attendu. La racine passe avant les dossiers : une
-- cle dupliquee ne doit jamais faire perdre la valeur vivante du bon type.
local function findValue(tree: Instance, key: string, expected: string): Located?
	local value = tree:GetAttribute(key)

	if value ~= nil and typeof(value) == expected then
		return { owner = tree, value = value }
	end

	for _, folder in tree:GetChildren() do
		local candidate = folder:GetAttribute(key)

		if candidate ~= nil and typeof(candidate) == expected then
			return { owner = folder, value = candidate }
		end
	end

	return nil
end

local function readValues(tree: Instance): { [string]: any }
	local values: { [string]: any } = {}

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

local function setAttribute(owner: Instance, key: string, value: any, module: ModuleScript): boolean
	local ok, err = pcall(function()
		owner:SetAttribute(key, value)
	end)

	if ok then
		noteWrite(owner, key, value)
		return true
	end

	reportOnce({
		code = "Nodeal.ConfigWrite",
		severity = "Error",
		module = module:GetFullName(),
		message = `Could not write attribute '{key}': {err}`,
	})

	return false
end

-- Ecrit la valeur dans le bon conteneur. Un attribut du bon type deja present n'est
-- jamais touche ; un attribut du mauvais type cede la place a une valeur vivante du bon
-- type si elle existe ailleurs, sinon au defaut du source. Une valeur editee dans le
-- source (`#config`) prend le pas : c'est le seul cas ou l'attribut est ecrase.
local function writeAttribute(tree: Instance, target: Instance, key: string, entry: Entry, edits: Edits?): ()
	local kind = entry.declaration.kind

	if not SUPPORTED_KINDS[kind] then
		reportOnce({
			code = "Nodeal.ConfigTypeMismatch",
			severity = "Error",
			line = entry.declaration.line,
			module = entry.module:GetFullName(),
			message = `Type '{kind}' is not supported for configuration '{key}'.`,
		})

		return
	end

	local edited = edits and edits[key]

	if edited and edited.kind == kind then
		if target:GetAttribute(key) ~= edited.value then
			setAttribute(target, key, edited.value, entry.module)
		end

		return
	end

	local current = target:GetAttribute(key)
	local source: Instance? = nil

	if current == nil or typeof(current) ~= kind then
		local found = findValue(tree, key, kind)

		if found then
			current = found.value
			source = found.owner
		end
	end

	if current == nil or typeof(current) ~= kind then
		if setAttribute(target, key, entry.declaration.default, entry.module) and source then
			setAttribute(source, key, nil, entry.module)
		end

		return
	end

	-- Meme type : la valeur vivante gagne. On la deplace seulement si elle est ailleurs.
	if source and source ~= target then
		if setAttribute(target, key, current, entry.module) then
			setAttribute(source, key, nil, entry.module)
		end
	end
end

--// Recording //--
local function beginRecording(): any
	local recording = nil

	pcall(function()
		recording = ChangeHistoryService:TryBeginRecording("Nodeal Configurations")
	end)

	return recording
end

local function finishRecording(recording: any): ()
	if not recording then
		return
	end

	pcall(function()
		ChangeHistoryService:FinishRecording(recording, Enum.FinishRecordingOperation.Commit)
	end)
end

local function removeAttributes(entries: { { owner: Instance, name: string } }): ()
	if #entries == 0 then
		return
	end

	local recording = beginRecording()

	for _, entry in entries do
		local ok = pcall(function()
			entry.owner:SetAttribute(entry.name, nil)
		end)

		if ok then
			noteWrite(entry.owner, entry.name, nil)
		end
	end

	finishRecording(recording)
end

local function destroyAll(instances: { Instance }): ()
	if #instances == 0 then
		return
	end

	local recording = beginRecording()

	for _, instance in instances do
		instance:Destroy()
	end

	finishRecording(recording)
end

--// Apply //--
local function apply(desired: Desired, edits: Edits?): Instance?
	local root = findRoot()
	local hasDesired = next(desired.shared) ~= nil or next(desired.modules) ~= nil

	if not root then
		if not hasDesired then
			return nil
		end

		root = ensure(ServerStorage, ROOT_NAME, ROOT_CLASS)
	end

	local tree = root:FindFirstChild(TREE_NAME)

	if not tree then
		if not hasDesired then
			return nil
		end

		tree = ensure(root, TREE_NAME, TREE_CLASS)
	end

	local destination: { [string]: Instance } = {}
	local desiredKeys: { [string]: boolean } = {}

	for key in desired.shared do
		desiredKeys[key] = true
	end

	for _, bucket in desired.modules do
		for key in bucket do
			desiredKeys[key] = true
		end
	end

	-- 1. Creation et deplacement. Un attribut existant garde sa valeur : seul son
	-- proprietaire peut changer.
	for key, entry in desired.shared do
		writeAttribute(tree, tree, key, entry, edits)

		if tree:GetAttribute(key) ~= nil then
			destination[key] = tree
		end
	end

	for scope, bucket in desired.modules do
		local folder = ensure(tree, scope, TREE_CLASS)

		for key, entry in bucket do
			writeAttribute(tree, folder, key, entry, edits)

			if folder:GetAttribute(key) ~= nil then
				destination[key] = folder
			end
		end
	end

	-- 2. Nettoyage. Une cle qui n'est plus declaree est supprimee, qu'elle vienne de
	-- cette session ou d'une precedente. Avant la fin de l'indexation initiale, on ne
	-- supprime rien pour ne pas perdre la valeur d'un module pas encore lu.
	local doomed: { { owner: Instance, name: string } } = {}

	if settled then
		-- Les versions precedentes stockaient les cles dans des ValueBase. La valeur
		-- vit desormais dans un attribut : renommer une cle ne doit pas laisser l'objet
		-- obsolete derriere elle.
		local legacy: { Instance } = {}

		for _, descendant in tree:GetDescendants() do
			-- Un dossier de module ne doit jamais etre confondu avec une ancienne cle,
			-- meme si une version precedente lui avait donne une classe ValueBase.
			local container = descendant.Parent == tree and desired.modules[descendant.Name]

			if descendant:IsA("ValueBase") and not container then
				table.insert(legacy, descendant)
			end
		end

		destroyAll(legacy)

		local function collectStale(owner: Instance): ()
			for name in owner:GetAttributes() do
				local target = destination[name]

				-- La cle n'est plus declaree nulle part : elle disparait.
				if not desiredKeys[name] then
					table.insert(doomed, { owner = owner, name = name })
					continue
				end

				-- La cle est encore demandee mais vit ailleurs : cette copie est un reste.
				if target and target ~= owner and target:GetAttribute(name) ~= nil then
					table.insert(doomed, { owner = owner, name = name })
				end
			end
		end

		collectStale(tree)

		for _, folder in tree:GetChildren() do
			collectStale(folder)
		end
	end

	removeAttributes(doomed)

	-- 3. Dossiers de module vides.
	local folders: { Instance } = {}

	for _, folder in tree:GetChildren() do
		if desired.modules[folder.Name] or #folder:GetChildren() > 0 or next(folder:GetAttributes()) ~= nil then
			continue
		end

		table.insert(folders, folder)
	end

	destroyAll(folders)

	if next(tree:GetAttributes()) == nil and #tree:GetChildren() == 0 then
		destroyAll({ tree })
		return nil
	end

	return tree
end

--// Watch //--
local function unwatch(): ()
	for _, connection in watchers do
		connection:Disconnect()
	end

	for instance, connection in attributeWatchers do
		connection:Disconnect()
		attributeWatchers[instance] = nil
	end

	table.clear(watchers)
	table.clear(selfWrites)
	watched = nil
end

local function watchAttributes(instance: Instance): ()
	local previous = attributeWatchers[instance]

	if previous then
		previous:Disconnect()
	end

	attributeWatchers[instance] = instance.AttributeChanged:Connect(function(name: string)
		if isOwnWrite(instance, name) or updating then
			return
		end

		-- Une modification dans le panneau des proprietes est plus recente qu'une edition
		-- du source pas encore appliquee : elle doit gagner.
		pendingEdits[name] = nil
		schedule()
	end)
end

local function forgetAttributes(instance: Instance): ()
	local connection = attributeWatchers[instance]

	if connection then
		connection:Disconnect()
		attributeWatchers[instance] = nil
	end

	selfWrites[instance] = nil
end

local function watch(tree: Instance): ()
	if watched == tree then
		return
	end

	unwatch()
	watched = tree

	table.insert(watchers, tree.AttributeChanged:Connect(function(name: string)
		if isOwnWrite(tree, name) or updating then
			return
		end

		pendingEdits[name] = nil
		schedule()
	end))

	table.insert(watchers, tree.DescendantAdded:Connect(function(descendant)
		watchAttributes(descendant)

		if updating then
			return
		end

		schedule()
	end))

	table.insert(watchers, tree.DescendantRemoving:Connect(function(descendant)
		forgetAttributes(descendant)

		if updating then
			return
		end

		schedule()
	end))

	for _, descendant in tree:GetDescendants() do
		watchAttributes(descendant)
	end
end

--// Rewrite //--
-- Si le module est ouvert dans l'editeur, `module.Source` peut etre en retard sur le
-- texte affiche. `GetEditorSource` et `EditTextAsync` permettent de lire et de modifier
-- la version que l'utilisateur voit reellement, sans remplacer tout le document.
local function readSource(module: ModuleScript): string?
	local ok, source = pcall(function()
		if ScriptEditorService then
			return ScriptEditorService:GetEditorSource(module)
		end

		return module.Source
	end)

	if ok and type(source) == "string" then
		return source
	end

	local fallback, direct = pcall(function()
		return module.Source
	end)

	if fallback and type(direct) == "string" then
		return direct
	end

	return nil
end

local function findDocument(module: ModuleScript): any?
	if not ScriptEditorService then
		return nil
	end

	local ok, document = pcall(function()
		return ScriptEditorService:FindScriptDocument(module)
	end)

	return if ok then document else nil
end

-- Position 1-based (ligne, caractere) du debut de `offset` dans `source`.
local function positionAt(source: string, offset: number): (number, number)
	local line, character = 1, 1
	local index = 1

	while index <= offset do
		local byte = source:byte(index)

		if byte == 10 then
			line += 1
			character = 1
		elseif byte ~= 13 then
			character += 1
		end

		index += 1
	end

	return line, character
end

-- Ne remplace que la zone qui a change entre les deux versions. Une reecriture complete
-- du document deplace le curseur et l'historique ; une edition de plage reste locale.
local function editRange(document: any, current: string, updated: string): (boolean, string?)
	local shortest = math.min(#current, #updated)
	local prefix = 0

	while prefix < shortest and current:byte(prefix + 1) == updated:byte(prefix + 1) do
		prefix += 1
	end

	local suffix = 0

	while suffix < shortest - prefix and current:byte(#current - suffix) == updated:byte(#updated - suffix) do
		suffix += 1
	end

	local startLine, startCharacter = positionAt(current, prefix)
	local endLine, endCharacter = positionAt(current, #current - suffix)
	local text = updated:sub(prefix + 1, #updated - suffix)

	local ok, success, err = pcall(function()
		return document:EditTextAsync(text, startLine, startCharacter, endLine, endCharacter)
	end)

	if not ok then
		return false, tostring(success)
	end

	if not success then
		return false, tostring(err)
	end

	return true, nil
end

local function isVersionMismatch(err: string?): boolean
	return type(err) == "string" and err:find("Version mismatch", 1, true) ~= nil
end

type Prepare = (source: string) -> (string?, boolean, { Issue })

local function writeSource(module: ModuleScript, prepare: Prepare, fallback: string): (boolean, boolean, { Issue }, string?, string?)
	local document = findDocument(module)

	if document then
		local attempts = 0

		while true do
			local current = readSource(module)

			if not current then
				return false, false, {}, "Could not read the open document.", nil
			end

			local target, changed, issues = prepare(current)

			if #issues > 0 then
				return false, true, issues, nil, nil
			end

			if not changed or not target then
				return true, false, {}, nil, current
			end

			local selectionOk, cursorLine, cursorCharacter, anchorLine, anchorCharacter = pcall(function()
				return document:GetSelection()
			end)

			local edited, err = editRange(document, current, target)

			if edited then
				local readBack, afterLine, afterCharacter = pcall(function()
					return document:GetSelection()
				end)

				-- `EditTextAsync` peut deplacer le curseur. On ne le restaure que s'il a
				-- effectivement bouge, pour ne pas forcer un scroll inutile.
				if
					selectionOk
					and readBack
					and type(cursorLine) == "number"
					and type(cursorCharacter) == "number"
					and (afterLine ~= cursorLine or afterCharacter ~= cursorCharacter)
				then
					pcall(function()
						document:RequestSetSelectionAsync(cursorLine, cursorCharacter, anchorLine, anchorCharacter)
					end)
				end

				-- La signature est la version que Nodeal a demandee, pas une relecture qui
				-- pourrait deja contenir une frappe de l'utilisateur : cette frappe doit rester
				-- une edition a appliquer, pas un echo de notre propre ecriture.
				return true, false, {}, nil, target
			end

			attempts += 1

			-- Studio peut refuser une edition quand une autre vient d'etre appliquee : la
			-- version du document a change entre la lecture et l'ecriture. On relit et on
			-- reessaie au lieu de signaler une erreur qui se resout seule.
			if not isVersionMismatch(err) or attempts >= 3 then
				-- Ne jamais remplacer tout le Source d'un document ouvert : l'editeur
				-- afficherait autre chose que la propriete et le curseur sauterait.
				return false, false, {}, err or "Could not modify the document.", nil
			end

			task.wait(0.05)
		end
	end

	local ok, err = pcall(function()
		module.Source = fallback
	end)

	return ok, false, {}, if ok then nil else tostring(err), if ok then fallback else nil
end

-- Le source est la seule trace de l'etat des branches et des valeurs : on le reecrit
-- quand un marqueur ou un litteral #config change. Une passe sans changement n'ecrit rien.
local function rewrite(values: { [string]: any }, preserved: Preserved?): ()
	if RunService:IsRunning() then
		return
	end

	local modules: { ModuleScript } = {}
	local seen: { [ModuleScript]: boolean } = {}

	for module in observed do
		if module.Parent then
			seen[module] = true
			table.insert(modules, module)
		end
	end

	-- Un module qui ne declare que des #generate n'a aucun attribut : il doit pourtant
	-- participer a la passe pour recevoir sa valeur.
	for module in generators do
		if not module.Parent then
			generators[module] = nil
			startupPending[module] = nil
		elseif not seen[module] then
			seen[module] = true
			table.insert(modules, module)
		end
	end

	-- Un module dont toutes les directives ont disparu peut encore porter des marqueurs :
	-- il reste suivi jusqu'a ce que son source soit propre.
	for module in leftovers do
		if not module.Parent then
			leftovers[module] = nil
		elseif not seen[module] then
			seen[module] = true
			table.insert(modules, module)
		end
	end

	for _, module in modules do
		local current = readSource(module)

		if not current then
			reportOnce({
				code = "Nodeal.SourceRead",
				severity = "Error",
				module = module:GetFullName(),
				message = "Could not read the module source.",
			})

			continue
		end

		local cache: { [string]: any } = {}
		local regenerateAll = startupPending[module] == true

		local function prepare(source: string): (string?, boolean, { Issue })
			local applied = Directives.apply(source, values, preserved and preserved[module] or nil)

			if #applied.issues > 0 then
				return nil, false, applied.issues
			end

			local base = applied.source or source
			local generated = nil

			-- Avant le parsing initial, on ne genere rien : la passe de settle s'en charge
			-- pour toutes les declarations a la fois.
			if settled then
				generated = Directives.generate(base, {
					regenerateAll = regenerateAll,
					cache = cache,
					generator = generateValue,
				})

				if #generated.issues > 0 then
					return nil, false, generated.issues
				end
			end

			local target = generated and generated.source or base

			return target, applied.changed or (generated ~= nil and generated.changed), {}
		end

		local target, changed, issues = prepare(current)

		for _, entry in issues do
			reportOnce({
				code = entry.code,
				message = entry.message,
				severity = entry.severity,
				line = entry.line,
				module = module:GetFullName(),
			})
		end

		if #issues > 0 then
			continue
		end

		if not changed or not target then
			leftovers[module] = nil
			sourceWrites[module] = nil
			startupPending[module] = nil
			continue
		end

		local now = os.clock()
		local state = sourceWrites[module]

		if state and state.signature == target then
			-- La meme edition est deja en attente : laisser le document se mettre a jour.
			if now - state.at < 1 then
				continue
			end

			-- Elle revient malgre tout : on coupe la boucle au lieu d'ecrire sans fin.
			if state.count >= 8 and now - state.at < 3 then
				if not state.warned then
					state.warned = true
					reportOnce({
						code = "Nodeal.SourceLoop",
						severity = "Warning",
						module = module:GetFullName(),
						message = "The source rewrite is looping; retrying in a few seconds.",
					})
				end

				continue
			end
		end

		local ok, blocked, writeIssues, err, written = writeSource(module, prepare, target)
		local signature = written or target

		for _, entry in writeIssues do
			reportOnce({
				code = entry.code,
				message = entry.message,
				severity = entry.severity,
				line = entry.line,
				module = module:GetFullName(),
			})
		end

		if blocked then
			continue
		end

		local writtenAt = os.clock()
		local previous = sourceWrites[module]

		if previous and previous.signature == signature and writtenAt - previous.at < 3 then
			previous.count += 1
			previous.at = writtenAt
		else
			sourceWrites[module] = {
				signature = signature,
				at = writtenAt,
				count = 1,
				warned = false,
			}
		end

		if ok then
			leftovers[module] = nil
			startupPending[module] = nil
		else
			reportOnce({
				code = "Nodeal.SourceWrite",
				severity = "Error",
				module = module:GetFullName(),
				message = `Could not rewrite the module: {err}`,
			})
		end
	end
end

--// Sync //--
-- Deux declarations identiques ne doivent pas relancer une passe : l'indexation tourne
-- a chaque frappe, l'arbre n'a pas a etre reconstruit pour rien.
local function sameDeclarations(current: { [string]: Declaration }?, upcoming: { [string]: Declaration }?): boolean
	if current == nil then
		return upcoming == nil
	end

	if upcoming == nil then
		return false
	end

	for key, declaration in current do
		local other = upcoming[key]

		if not other or other.kind ~= declaration.kind or other.default ~= declaration.default or other.origin ~= declaration.origin then
			return false
		end
	end

	for key in upcoming do
		if not current[key] then
			return false
		end
	end

	return true
end

local function generatorShape(scanned: Directives.ScanResult): string?
	if #scanned.generates == 0 then
		return nil
	end

	local parts = table.create(#scanned.generates)

	for index, entry in scanned.generates do
		parts[index] = `{entry.name}:{entry.signature}:{entry.needsValue and "1" or "0"}`
	end

	return table.concat(parts, "\n")
end

local function armStartupGeneration(): ()
	for module in generators do
		if module.Parent then
			startupPending[module] = true
		end
	end
end

local function flush(): ()
	if updating or flushing then
		return
	end

	-- Rien n'est ecrit pendant une session de jeu. La demande est gardee pour l'arret :
	-- une edition faite pendant un test ne doit pas disparaitre au retour en edition.
	if RunService:IsRunning() then
		runPending = true
		watchRunState()
		return
	end

	local desired, issues = collect()

	for _, entry in issues do
		reportOnce(entry)
	end

	flushing = true

	-- Les editions du source arrivees avant cette passe sont figees : celles qui
	-- arrivent pendant la reecriture (qui rend la main) resteront pour la suivante.
	local edits = pendingEdits
	pendingEdits = {}

	-- Le module qui a fourni une valeur ne doit pas voir son propre litteral reecrit :
	-- une frappe supplementaire pendant la passe ne doit pas etre ecrasee.
	local preserved: Preserved? = nil

	for key, edit in edits do
		preserved = preserved or {}
		local keys = preserved[edit.module]

		if not keys then
			keys = {}
			preserved[edit.module] = keys
		end

		keys[key] = true
	end

	local ok, err = pcall(function()
		updating = true

		local tree = apply(desired, edits)

		if tree then
			watch(tree)
		else
			unwatch()
		end

		-- La reecriture ne touche plus l'arbre : on relache la garde avant de modifier
		-- les sources, pour ne pas ignorer une modification faite pendant l'edition.
		updating = false
		rewrite(tree and readValues(tree) or {}, preserved)
	end)

	updating = false
	flushing = false

	if not ok then
		error(err, 0)
	end
end

schedule = function(): ()
	if scheduled then
		return
	end

	scheduled = true

	-- `task.defer` compte chaque nouvelle passe differee dans une meme chaine et finit
	-- par lever une erreur de re-entrance quand nos propres ecritures se reecoutent.
	-- Un delai court coalesce les frappes et repart d'une chaine propre a chaque passe.
	task.delay(0.05, function()
		scheduled = false

		if flushing then
			schedule()
			return
		end

		local ok, err = pcall(flush)

		if not ok then
			warn(`[Nodeal] Config: {err}`)
		end
	end)
end

-- Le passage de `IsRunning` a l'arret n'a pas d'evenement : on attend la fin de la
-- session uniquement quand une passe a ete refusee, puis on rejoue cette passe.
watchRunState = function(): ()
	if runWatcher then
		return
	end

	runWatcher = true

	task.spawn(function()
		while RunService:IsRunning() do
			task.wait(0.5)
		end

		runWatcher = false

		if runPending then
			runPending = false
			schedule()
		end
	end)
end

-- Un source revenu exactement a la derniere version ecrite par Nodeal annule les
-- editions intermediaires qui n'ont pas encore ete appliquees.
local function forgetPending(module: Instance): ()
	for key, edit in pendingEdits do
		if edit.module == module then
			pendingEdits[key] = nil
		end
	end
end

--// API //--
function Config.observe(module: ModuleScript, source: string): ()
	if not module:IsA("ModuleScript") then
		return
	end

	local scanned = Directives.scan(source)

	for _, entry in scanned.issues do
		reportOnce({
			code = entry.code,
			message = entry.message,
			severity = entry.severity,
			line = entry.line,
			module = module:GetFullName(),
		})
	end

	local declarations: { [string]: Declaration } = {}

	for _, declaration in scanned.declarations do
		local current = declarations[declaration.key]

		-- Une declaration explicite gagne toujours sur une cle deduite d'une condition.
		if not current or (current.origin ~= "config" and declaration.origin == "config") then
			declarations[declaration.key] = declaration
		end
	end

	local upcoming: { [string]: Declaration }? = next(declarations) ~= nil and declarations or nil
	local current = observed[module]
	local wasTracked = leftovers[module] == true
	local tracked = false

	-- Les #generate ne produisent pas d'attribut, mais leur signature indique si une
	-- valeur manque ou si le generateur a change. Elle doit etre mise a jour avant le
	-- retour anticipe, sinon une nouvelle ligne ne serait jamais traitee.
	local generatorSignature = generatorShape(scanned)
	local generatorsChanged = generators[module] ~= generatorSignature

	if generatorSignature then
		generators[module] = generatorSignature
	else
		generators[module] = nil
		startupPending[module] = nil
	end

	-- La structure des branches fait partie de l'etat analyse : modifier un seuil ou une
	-- negation doit passer meme si les declarations, elles, n'ont pas bouge.
	local shape = table.concat(scanned.branches, "\n")
	local previousShape = shapes[module]
	local shapeChanged = previousShape ~= nil and previousShape ~= shape

	if shape ~= "" then
		shapes[module] = shape
	else
		shapes[module] = nil
	end

	-- Un module peut encore porter des marqueurs alors que toutes ses directives ont
	-- disparu (y compris pendant que le plugin etait ferme) : on le suit jusqu'a ce que
	-- son source soit propre.
	if upcoming == nil then
		tracked = Directives.hasMarkers(source)
	end

	-- Renommer un module deplace son dossier : la comparaison des declarations ne le voit pas.
	local renamed = current ~= nil and names[module] ~= module.Name

	-- Ce source est exactement celui que Nodeal vient d'ecrire : les attributs sont deja
	-- a jour. Le relire comme une edition manuelle ferait un aller-retour inutile.
	local written = sourceWrites[module]
	local ownWrite = written ~= nil and written.signature == source

	-- L'arbre peut avoir ete supprime pendant que le source ne bougeait pas. Re-coller
	-- le meme code doit alors le reconstruire, au lieu de le croire deja synchronise.
	local treeMissing = false

	if upcoming ~= nil then
		local root = findRoot()
		treeMissing = root == nil or root:FindFirstChild(TREE_NAME) == nil
	end

	-- Un litteral `#config` modifie dans le code devient la nouvelle valeur de l'attribut.
	-- Les conditions, elles, ne sont pas des valeurs : changer un seuil reevalue les
	-- branches mais ne doit pas ecraser la configuration.
	if not ownWrite and current and upcoming then
		for key, declaration in upcoming do
			local previous = current[key]

			if
				previous
				and previous.origin == "config"
				and declaration.origin == "config"
				and previous.kind == declaration.kind
				and previous.default ~= declaration.default
			then
				pendingEdits[key] = {
					kind = declaration.kind,
					value = declaration.default,
					module = module,
				}
			end
		end
	end

	if
		sameDeclarations(current, upcoming)
		and wasTracked == tracked
		and not renamed
		and not shapeChanged
		and not generatorsChanged
		and not treeMissing
	then
		return
	end

	observed[module] = upcoming
	names[module] = module.Name

	if tracked then
		leftovers[module] = true
	else
		leftovers[module] = nil
	end

	if ownWrite then
		forgetPending(module)
		return
	end

	schedule()
end

function Config.forget(module: Instance): ()
	if
		not observed[module]
		and not leftovers[module]
		and not names[module]
		and shapes[module] == nil
		and generators[module] == nil
		and startupPending[module] == nil
	then
		return
	end

	observed[module] = nil
	shapes[module] = nil
	leftovers[module] = nil
	names[module] = nil
	generators[module] = nil
	startupPending[module] = nil
	sourceWrites[module] = nil
	forgetPending(module)
	schedule()
end

-- Marque l'indexation initiale terminee. A partir de la, une cle absente du parse est
-- obsolete et peut etre supprimee. C'est aussi le moment ou chaque #generate recoit
-- sa valeur de session.
function Config.settle(): ()
	if RunService:IsRunning() then
		return
	end

	if not settled then
		settled = true
		armStartupGeneration()
	end

	schedule()
end

-- Force une passe immediate et complete : utile pour un test.
function Config.flush(): ()
	if not settled then
		settled = true
		armStartupGeneration()
	end

	flush()
end

function Config.onIssue(handler: ((issue: Issue) -> ())?): ()
	issueHandler = handler
end

function Config.getRoot(): Instance?
	local root = findRoot()
	return root and root:FindFirstChild(TREE_NAME)
end

return Config
