--[[
    © 2026 Nodeal. All rights reserved.

    This source code is open-source and free for modification and use in your projects.
    However, you may not sell, sublicense, or distribute this framework (or 
    any rebranded version of it) as a standalone product.

    Any public use or redistribution of this module requires this header 
    to remain intact in the source code. For the complete license terms, 
    please visit: https://www.nodeal.dev/license
]]

-- Generateurs utilises par `#generate`. Le module ne connait pas la syntaxe des
-- directives : Config lui passe une specification deja validee.

export type Spec = {
	name: string,
	kind: string,
	length: number?,
	min: number?,
	max: number?,
	signature: string,
}

local ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
local rng: any = nil

local function nextInt(min: number, max: number): number
	if not rng then
		local ok, created = pcall(function()
			return Random.new()
		end)

		if ok then
			rng = created
		end
	end

	if rng then
		return rng:NextInteger(min, max)
	end

	return math.random(min, max)
end

local function randomString(length: number, alphabet: string): string
	local chars = table.create(length)

	for index = 1, length do
		local offset = nextInt(1, #alphabet)
		chars[index] = alphabet:sub(offset, offset)
	end

	return table.concat(chars)
end

local Generate = {}

function Generate.value(spec: Spec, httpService: any?): any
	if spec.name == "uuid" then
		-- Le generateur officiel de Roblox evite de reimplementer le format UUID v4.
		if not httpService then
			error("HttpService is required to generate a uuid.")
		end

		return httpService:GenerateGUID(false)
	end

	if spec.name == "string" then
		return randomString(spec.length or 16, ALPHABET)
	end

	if spec.name == "number" then
		return nextInt(spec.min or 0, spec.max or 1000000)
	end

	if spec.name == "boolean" then
		return nextInt(0, 1) == 1
	end

	error(`Unknown generator: {spec.name}`)
end

return Generate
