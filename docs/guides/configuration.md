---
title: "Configuration"
description: "Reference guide for the Nodeal runtime Manifest, container root tags, context attributes, compile-time configuration, and environment settings."
category: "Architecture"
order: 12
---

Nodeal provides straightforward configuration options to customize runtime optimization, logging privacy, root container discovery, environment scoping, and compile-time build branches.

Most settings are declared as **Roblox Attributes** on the runtime **`Manifest`** object and root folder containers.

---

## Runtime Manifest

The runtime uses a `Configuration` instance named `Manifest` located under its hierarchy:

* `ReplicatedStorage`
  * `Global` *(Folder)*
    * `Runtime` *(Script)*
      * `Manifest` *(Configuration)*

### Manifest Attributes

| Attribute | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| **`TagRoot`** | `string` | `"NodealRoot"` | The `CollectionService` tag used by the bootstrapper to discover framework root folders. |
| **`OptimizeProduction`** | `boolean` | `true` | When active outside Studio: disables debug callsite trace generation and shortens internal identifier strings for speed. |
| **`PrivatePrint`** | `boolean` | `true` | When running in production: suppresses all `print()` outputs to prevent client log leaks. |
| **`PrivateWarn`** | `boolean` | `true` | When running in production: suppresses all `warn()` outputs in live games. |
| **`PrivateError`** | `boolean` | `true` | When running in production: raises a bare error (no message, no trace) instead of exposing stack traces to players. |
| **`IntegrityWatch`** | `boolean` | `false` | Opt-in client watchdog: every 5 seconds, re-checks that the sealed tables are still frozen, the metatables were not swapped and tracked functions kept their source. Only required if your game needs active tamper detection. |

---

## Root Container Attributes

Any folder in your game can be designated as a Nodeal root container by tagging it with the `TagRoot` tag (e.g. using Roblox Studio's Tag Editor or the Nodeal Setup wizard).

Root containers support the following attributes:

| Attribute | Type | Description |
| :--- | :--- | :--- |
| **`ContextServer`** | `boolean` | When `true`, this root container and its children will only be loaded and executed on the **Server**. |
| **`ContextClient`** | `boolean` | When `true`, this root container and its children will only be loaded and executed on the **Client**. |
| **`PriorityServer`** | `number` | Overrides the default execution priority order for modules in this container when loading on the server. |
| **`PriorityClient`** | `number` | Overrides the default execution priority order for modules in this container when loading on the client. |

---

## Module Attributes

During editing in Studio, the background Pre-Parser serializes metadata directly onto each `ModuleScript`:

| Attribute | Type | Description |
| :--- | :--- | :--- |
| **`ContentHeader`** | `string` | Serialized array of module-level decorators (`@priority`, `@server`, `@client`). |
| **`ContentPayload`** | `string` | Serialized dictionary of method-level decorators and collection endpoints. |
| **`ResolvedPriority`** | `number` | Topological sorting order calculated from static dependencies. |
| **`ContentExcluded`** | `boolean` | When `true`, instructs the runtime to skip this module during execution. |

---

## Compile-time Configuration

Nodeal modules can declare values that live outside the source. The plugin owns a single tree in `ServerStorage`:

* `ServerStorage`
  * `Nodeal` *(RayValue)*
    * `Packages` *(RayValue)* — installation metadata
    * `Configurations` *(Configuration)* — shared keys are its own attributes
      * `Region` *(attribute)* = `"eu"`
      * `InventoryService` *(Configuration)* — keys declared by that module only
        * `Debug` *(attribute)* = `false`
        * `MaxRequests` *(attribute)* = `20`

A key used by more than one module, or only inferred from a condition, is an attribute directly on `Configurations`. A key declared with `#config` and used by a single module is an attribute on that module's `Configuration`.

The tree is exclusive to Nodeal. Before the initial indexing pass completes, nothing is removed, so a slow index can never delete a value before it has been read. After that pass, every parse reconciles the tree: a key that is no longer declared is deleted, and a new key is created with its source default. Nothing here is replicated, because conditions are resolved by the editor plugin and never read at runtime.

### Declaring a key

```lua
local DEBUG: boolean = false --#config Debug
local MAX_REQUESTS: number = 20 --#config MaxRequests
local GREETING = "hello" --#config Greeting
```

The annotation decides the attribute type:

| Annotation | Attribute |
| :--- | :--- |
| `boolean` | `boolean` |
| `number` | `number` |
| `string` | `string` |

Any other annotation is rejected when the module is indexed, and the key is not created until it uses one of these three types.

Without an annotation the key is always a string attribute, so it can hold anything; the literal is stored as text. A flag used in a bare condition (`--#if Debug`) must therefore be annotated `boolean`, otherwise the condition compares a string. The optional token after `#config` renames the key, which is useful when the variable name is not the name you want in the Explorer. A trailing `--` comment after the key is allowed, so the declaration can stay self-documenting. The key itself must be a valid attribute name; a malformed `#config` line is reported in the Output window and does not declare a key.

The local itself is only a declaration read by the plugin. Branching comes from the commented blocks, never from reading the local at runtime.

Keys referenced in a build condition are created automatically, with their type and default inferred from the first literal comparison:

```lua
--#if Target == "Server"   -- Configurations/Target     = "Server"
--#if Debug                -- Configurations/Debug      = false
--#if MaxRequests > 10     -- Configurations/MaxRequests = 10
```

A `#config` declaration always wins over the inferred version of the same key.

### Lifecycle

* A missing key becomes an attribute, created with the default written in the source. Deleting an attribute recreates it from the literal currently in the source on the next pass.
* The attribute and the `#config` literal are two views of the same value. Editing a literal while the plugin is running updates the attribute; changing the attribute rewrites every literal of that key. On startup, an existing attribute is authoritative and differing literals are realigned to it. Values inferred from a condition (`--#if Max > 10`) are not values: changing the comparison re-evaluates the branches without touching the attribute.
* Changing an attribute rewrites the literal of every `#config` declaration of that key. Only the literal changes: indentation, spacing, tabs and the comment after the key stay exactly where they were. Modules open in the script editor are updated through a targeted `ScriptEditorService` edit, so the editor buffer follows the attribute without replacing the whole document. A declaration being edited in the source is preserved for that pass; only its other copies are rewritten.
* When a key disappears from the source, its attribute is removed on the next pass. This is safe because nobody else is supposed to write in `Configurations`.
* A key used by several modules, or only inferred from a condition, lives on `Configurations` itself. The value is moved rather than recreated, so it survives the move.
* Removals run inside a `ChangeHistoryService` transaction, so one undo restores the batch.
* `ValueBase` children left by older versions are removed once the tree is reconciled, since keys now live in attributes.

### Build branches

`#if` comments out the branches that do not apply and uncomments those that do:

```lua
--#if Debug
print("debug")           -- active when Debug is true
--#elseif Target == "dev"
print("development")
--#else
print("production")
--#endif
```

An inactive line of code is prefixed with `--|` after its indentation (existing comments are left untouched, they are already inert):

```lua
--| print("debug")
```

The marker is the only state stored for the branches. There is no module metadata and no side file: removing the marker by hand restores the original line exactly. Directive lines themselves are never commented, so the block stays readable and parseable.

* Conditions accept literals, identifiers, `==`, `~=`, `<`, `<=`, `>`, `>=`, parentheses, `and`, `or`, and `not`. The expression must evaluate to a boolean.
* Nested blocks are supported.
* A branch boundary must fall between whole statements. Nodeal comments lines, it never splits an expression or a table across two branches.
* A malformed tree (unclosed `#if`, stray `#else`, invalid condition) leaves that module's source untouched until it is fixed.
* `#config` lines are never commented, even inside an inactive block, so the key keeps existing.
* When a module no longer declares any directive, its leftover `--|` markers are removed on the next pass.
* Nothing is written while the game is running (`RunService:IsRunning()`).
* A project without any directive creates no instance at all.

Directives are only read from Nodeal modules (a module that returns `__(...)`), and only outside comments and long strings, so an example inside a doc comment is inert.

---

## Execution Contexts

Nodeal modules run in one of three contexts based on their physical placement or docblock tags:

| Context | Recommended Location | Scoping Decorator | Behavior |
| :--- | :--- | :--- | :--- |
| **Server** | `ServerStorage` or `ServerScriptService` | `@server true` | Runs exclusively on the game server. Never sent to clients. |
| **Client** | `StarterPlayerScripts` | `@client true` | Runs locally on the client machine. Never executed on the server. |
| **Shared** | `ReplicatedStorage` | *(Default for shared folders)* | Replicated and available in both Server and Client environments. |
