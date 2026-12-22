# Cheat Engine coverage

All 2507 names in Cheat Engine 7.7.0.10621's Lua and Auto Assembler, and what each does in Wraith.
A number after one is how many of 58 real tables use it. For a class's member, that's any member of that name.

Made by `table/tests/coverage` from `coverage/`. Change those, not this.

| | Names | Used by a table | |
|---|---|---|---|
| Done | 555 | 163 | Works |
| Done, with limits | 994 | 136 | Does what tables use it for |
| To do | 95 | 1 | Wraith has all it takes |
| To do, partly | 141 | 7 | Will do what tables use it for, not all of it |
| Needs more of Wraith | 10 | 1 | Wraith's API has to grow first |
| Later | 60 | 0 | Possible, but few tables use it |
| Ignored | 136 | 16 | Does nothing, or gives a harmless answer |
| No | 516 | 36 | Raises an error that says why |

## Most used

What's in 10 or more of the tables, but for class members.

| | Tables | | |
|---|---|---|---|
| `alloc` | 54 | Done | Converted |
| `dealloc` | 54 | Done | Converted |
| `label` | 53 | Done | Converted |
| `registersymbol` | 53 | Done | Converted |
| `unregistersymbol` | 52 | Done | Converted |
| `aobscanmodule` | 48 | Done | Converted |
| `getAddressList` | 33 | Done | A tweak, a script's data or an entry of the player's list |
| `readInteger` | 32 | Done | `Memory` |
| `getAddress` | 31 | Done | `CheatEngine.address`, then `Addresses.find` |
| `process` | 31 | Done | The game, already open. Others give nil |
| `readmem` | 29 | Done | Converted, unless it copies code whose bytes the table doesn't have |
| `print` | 29 | Done | The log |
| `createStringlist` | 26 | Done | Lua |
| `registerSymbol` | 26 | Done | `Addresses.add`, `remove`, `nameOf` and `list` |
| `unregisterSymbol` | 26 | Done | `Addresses.add`, `remove`, `nameOf` and `list` |
| `readPointer` | 25 | Done | `Memory` |
| `syntaxcheck` | 24 | Done | Fixed answers |
| `writeBytes` | 23 | Done, with limits | `Memory`, and `Code.patchBytes` for code, which `Memory` won't write |
| `AOBScan` | 22 | Done | `Searches`, for `bytes` in all memory, modules included |
| `createFoundList` | 22 | Done | `Search.hits` |
| `createMemScan` | 22 | Done, with limits | `Searches`. No custom types, binary or saved results |
| `openProcess` | 22 | Done | The game, already open. Others give nil |
| `getModuleSize` | 21 | Done | `Memory.modules`, `regions` and `exported` |
| `readBytes` | 21 | Done | `Memory` |
| `getAddressSafe` | 19 | Done | `CheatEngine.address`, then `Addresses.find` |
| `showMessage` | 19 | Done | A toast, and the log |
| `getMainForm` | 18 | Ignored | CE's own windows, which tables only hide or own timers with |
| `writeInteger` | 18 | Done, with limits | `Memory`, and `Code.patchBytes` for code, which `Memory` won't write |
| `sleep` | 16 | Done | `Tasks` |
| `getProcessIDFromProcessName` | 15 | Done | The game, already open. Others give nil |
| `getNameFromAddress` | 14 | Done | `Addresses.add`, `remove`, `nameOf` and `list` |
| `showSelectionList` | 14 | Done | A window of Wraith's, and the script waits for the answer |
| `inputQuery` | 13 | Done | A window of Wraith's, and the script waits for the answer |
| `getMemoryViewForm` | 12 | Ignored | CE's own windows, which tables only hide or own timers with |
| `io.open` | 12 | Done | `Files` |
| `keyDown` | 12 | Done, with limits | `Input.press` and `turn`, while the game is in front |
| `keyUp` | 12 | Done, with limits | `Input.press` and `turn`, while the game is in front |
| `mono_class_enumFields` | 12 | Done, with limits | `ManagedRuntime`, in Mono, IL2CPP and CoreCLR. Classes, methods and fields are numbers only these functions know |
| `mono_class_enumMethods` | 12 | Done, with limits | `ManagedRuntime`, in Mono, IL2CPP and CoreCLR. Classes, methods and fields are numbers only these functions know |
| `mono_compile_method` | 12 | Done, with limits | `ManagedRuntime`, in Mono, IL2CPP and CoreCLR. Classes, methods and fields are numbers only these functions know |
| `mono_findClass` | 12 | Done, with limits | `ManagedRuntime`, in Mono, IL2CPP and CoreCLR. Classes, methods and fields are numbers only these functions know |
| `mono_method_getSignature` | 12 | Done, with limits | `ManagedRuntime`, in Mono, IL2CPP and CoreCLR. Classes, methods and fields are numbers only these functions know |
| `onMemRecPostExecute` | 12 | Done | A tweak, a script's data or an entry of the player's list |
| `os.execute` | 12 | Done, with limits | `mkdir`, with `Files.makeFolder`. It runs no programs |
| `os.getenv` | 12 | Done, with limits | The ones tables ask for, like `USERPROFILE` |
| `os.rename` | 12 | Done | `Files` |
| `pause` | 12 | Done | `Debugger.hold`, on each thread that isn't Wraith's |
| `readQword` | 12 | Done | `Memory` |
| `unpause` | 12 | Done | `Debugger.hold`, on each thread that isn't Wraith's |
| `aobscan` | 11 | Done | Converted |
| `luacall` | 11 | Done | Converted |
| `reassemble` | 11 | Done | Converted, unless it copies code whose bytes the table doesn't have |
| `writeQword` | 11 | Done, with limits | `Memory`, and `Code.patchBytes` for code, which `Memory` won't write |
| `writeSmallInteger` | 10 | Done, with limits | `Memory`, and `Code.patchBytes` for code, which `Memory` won't write |

## Address list

**Done.** A tweak, a script's data or an entry of the player's list.

- `AddressList` (8), `addresslist_createMemoryRecord`, `addresslist_getCount`, `addresslist_getMemoryRecord`, `addresslist_getMemoryRecordByDescription`, `addresslist_getMemoryRecordByID`, `addresslist_getSelectedRecord`, `addresslist_getSelectedRecords`, `addresslist_setSelectedRecord`, `createTableEntry`, `getAddressList` (33), `getTableEntry`, `memoryrecord_appendToEntry`, `memoryrecord_delete`, `memoryrecord_freeze`, `memoryrecord_getAddress`, `memoryrecord_getDescription`, `memoryrecord_getID`, `memoryrecord_getType`, `memoryrecord_getValue`, `memoryrecord_isActive`, `memoryrecord_isSelected`, `memoryrecord_onActivate`, `memoryrecord_onDeactivate`, `memoryrecord_onDestroy`, `memoryrecord_setAddress`, `memoryrecord_setColor`, `memoryrecord_setDescription`, `memoryrecord_setType`, `memoryrecord_setValue`, `memoryrecord_unfreeze`, `onMemRecPostExecute` (12), `onMemRecPreExecute`
- AddressList: `Count` (32), `createMemoryRecord` (9), `disableAllWithoutExecute`, `getCount` (4), `getMemoryRecord`, `getMemoryRecordByDescription` (25), `getMemoryRecordByID` (7), `getMemoryRecordsWithDescription`, `LoadedTableVersion`, `MemoryRecord` (12), `rebuildDescriptionCache`
- MemoryRecord: `Active` (24), `Address` (29), `AddressString`, `Aob` (4), `appendToEntry` (9), `beginEdit`, `Binary` (4), `Child` (11), `Count` (32), `CurrentAddress` (2), `CustomTypeName` (4), `delete` (4), `Description` (21), `destroy` (34), `disableWithoutExecute` (1), `DropDownCount` (2), `DropDownDescription` (1), `DropDownDescriptionOnly` (17), `DropDownLinked` (7), `DropDownLinkedMemrec` (7), `DropDownList` (24), `DropDownValue` (1), `endEdit`, `getActive`, `getAddress` (3), `getChild` (2), `getCurrentAddress`, `getDescription`, `getOffset`, `getOffsetCount`, `getType`, `getValue`, `ID` (6), `Index` (17), `IsGroupHeader` (6), `IsReadable`, `NumericalValue`, `Offset` (17), `OffsetCount` (4), `OffsetText`, `OnActivate`, `OnDeactivate`, `OnDestroy`, `Options` (6), `Parent`, `reinterpret`, `setActive`, `setAddress` (5), `setDescription` (5), `setOffset` (2), `setOffsetCount` (2), `setType`, `setValue`, `ShowAsHex` (6), `ShowAsSigned` (4), `String` (8), `Type` (12), `Value` (7), `VarType`

**Done.** `Input.context`, while the table's Lua runs. A tweak's own key is Wraith's.

- `memoryrecord_getHotkey`, `memoryrecord_getHotkeyByID`, `memoryrecord_getHotkeyCount`, `memoryrecordhotkey_doHotkey`, `memoryrecordhotkey_getDescription`, `memoryrecordhotkey_getHotkeyString`, `memoryrecordhotkey_getID`, `memoryrecordhotkey_getOwner`, `memoryrecordhotkey_onHotkey`, `memoryrecordhotkey_onPostHotkey`
- MemoryRecord: `createHotkey`, `getHotkey`, `getHotkeyByID`, `getHotkeyCount`, `Hotkey` (14), `HotkeyCount` (14)
- MemoryRecordHotkey: `Action` (14), `Description` (21), `doHotkey`, `HotkeyString` (2), `ID` (6), `Keys` (12), `OnHotkey`, `OnPostHotkey`, `Owner`, `Value` (7)

**To do.** A tweak, a script's data or an entry of the player's list.

- `addresslist_doAddressChange`, `addresslist_doDescriptionChange`, `addresslist_doTypeChange`, `addresslist_doValueChange`, `memoryrecord_aob_getSize`, `memoryrecord_aob_setSize`, `memoryrecord_binary_getSize`, `memoryrecord_binary_getStartbit`, `memoryrecord_binary_setSize`, `memoryrecord_binary_setStartbit`, `memoryrecord_string_getSize`, `memoryrecord_string_getUnicode`, `memoryrecord_string_setSize`, `memoryrecord_string_setUnicode`
- AddressList: `doAddressChange`, `doDescriptionChange`, `doTypeChange`, `doValueChange`
- MemoryRecord: `OnValueChanged` (1), `OnValueChangedByUser`

**Done, with limits.** In a table's records. The list doesn't show one.

- `getCustomType` (1), `registerCustomTypeAutoAssembler`, `registerCustomTypeLua` (1)
- CustomType: `byteTableToValue`, `valueToByteTable`

**Done, with limits.** Remembered, though nothing shows it.

- AddressList: `getSelectedRecord`, `getSelectedRecords`, `OnAddressChange`, `OnAutoAssemblerEdit`, `OnDescriptionChange`, `OnTypeChange`, `OnValueChange`, `SelCount`, `SelectedRecord`, `setSelectedRecord`
- MemoryRecord: `AllowDecrease`, `AllowIncrease`, `Async`, `AsyncProcessing`, `Collapsed`, `Color` (8), `DisplayAsDropDownListItem` (23), `DontSave` (4), `DropDownReadOnly` (17), `IsAddressGroupHeader` (6), `isSelected`, `Selected`

**To do, partly.** Remembered, though nothing shows it.

- AddressList: `CheckboxColor`, `Header`, `List`, `MouseHighlightedRecord`, `PopupMenu`, `SelectedBackgroundColor`
- MemoryRecord: `AsyncProcessingTime`, `HasMouseOver`, `OnGetDisplayValue`

**Done, with limits.** What Lua sets runs in place of the record's own, if that's Lua or it has none.

- `memoryrecord_getScript`, `memoryrecord_setScript`
- MemoryRecord: `getScript`, `Script` (5), `setScript`

## Memory

**Done.** `Memory`.

- `compareMemory`, `copyMemory`, `enumMemoryRegions`, `getMemoryProtection`, `getMemoryRegionInfo`, `readByte` (3), `readByteLocal`, `readBytes` (21), `readBytesLocal`, `readDouble`, `readDoubleLocal`, `readFloat` (4), `readFloatLocal`, `readInteger` (32), `readIntegerLocal`, `readPointer` (25), `readPointerLocal`, `readQword` (12), `readQwordLocal`, `readShortInteger`, `readShortIntegerLocal`, `readSmallInteger` (7), `readSmallIntegerLocal`, `readString` (5), `readStringLocal` (2)

**To do.** `Memory`.

- `readBytesMin`, `readStringMin`

**Done.** `Code.alloc` and `free`.

- `allocateMemory` (3), `deAlloc`, `deAllocLocal`

**To do.** `Code.alloc` and `free`.

- `growMemoryRegion`

**Done.** `Memory` and `Files`.

- `readRegionFromFile`, `writeRegionToFile`

**Done.** Windows' `VirtualProtect`, through `Code.caller`.

- `fullAccess`, `setMemoryProtection`

**Done, with limits.** `Memory`, and `Code.patchBytes` for code, which `Memory` won't write.

- `writeByte` (2), `writeByteLocal`, `writeBytes` (23), `writeBytesLocal`, `writeDouble`, `writeDoubleLocal`, `writeFloat` (6), `writeFloatLocal`, `writeInteger` (18), `writeIntegerLocal`, `writePointer` (9), `writePointerLocal`, `writeQword` (11), `writeQwordLocal`, `writeShortInteger`, `writeShortIntegerLocal`, `writeSmallInteger` (10), `writeSmallIntegerLocal`, `writeString`, `writeStringLocal`

**No.** Memory shared with other processes.

- `allocateSharedMemory`, `allocateSharedMemoryLocal`, `createSection`, `deallocateSharedMemory`, `deallocateSharedMemoryLocal`, `mapViewOfSection`, `unMapViewOfSection`

## Bytes

**Done.** Lua.

- `bAnd` (3), `bNot`, `bOr` (3), `bShl`, `bShr`, `bXor`, `byteTableToDouble`, `byteTableToDword` (1), `byteTableToExtended`, `byteTableToFloat`, `byteTableToQword`, `byteTableToString`, `byteTableToWideString`, `byteTableToWord`, `doubleToByteTable`, `dwordToByteTable` (3), `extendedToByteTable`, `floatToByteTable`, `integerToUserData`, `md5memory` (2), `qwordToByteTable` (2), `signExtend`, `stringToByteTable` (4), `stringToMD5String`, `userDataToInteger`, `wideStringToByteTable`, `wordToByteTable`

**To do.** Lua.

- `rdtsc`

**To do, partly.** `rdtsc` and `cpuid` aren't reachable from Lua.

- `cpuid`

## Symbols

**Done.** `CheatEngine.address`, then `Addresses.find`.

- `errorOnLookupFailure` (2), `getAddress` (31), `getAddressSafe` (19)

**Done.** `Memory.modules`, `regions` and `exported`.

- `enumModules` (2), `enumSectionsOfModule`, `getCommonModuleList`, `getModuleSize` (21), `inModule`, `inSystemModule`

**Done.** `Addresses.add`, `remove`, `nameOf` and `list`.

- `createSymbolList`, `deleteAllRegisteredSymbols`, `enumRegisteredSymbolLists`, `enumRegisteredSymbols`, `getMainSymbolList`, `getNameFromAddress` (14), `getSymbolInfo`, `registerSymbol` (26), `unregisterSymbol` (26)
- SymbolList: `addModule`, `addSymbol`, `clear` (8), `deleteModule`, `deleteSymbol`, `getModuleList`, `getSymbolFromAddress`, `getSymbolFromString`, `getSymbolList`, `register`, `unregister`

**Done, with limits.** Asked last, wherever it asks to be.

- `registerAddressLookupCallback`, `registerSymbolLookupCallback`, `unregisterAddressLookupCallback`, `unregisterSymbolLookupCallback`

**Done.** RTTI, read in Lua through `Memory`.

- `getRTTIClassName`

**To do, partly.** `Memory.changes` would tell it, or polling as a table does.

- `debugger_onModuleLoad`, `registerModuleListCallback`

**Needs more of Wraith.** `Memory.exports`, as `exported` only finds one by name.

- `enumExports`

**Ignored.** Symbols are always ready.

- `enableKernelSymbols`, `enableWindowsSymbols`, `loadNewSymbols`, `reinitializeDotNetSymbolhandler`, `reinitializeSelfSymbolhandler`, `reinitializeSymbolhandler`, `searchPDBWhileLoading`, `symbolHandlerAddModule`, `symbolsDoneLoading`, `syncSymbolsNow`, `waitForDotNet`, `waitForExports`, `waitForPDB` (1), `waitForSections` (2), `waitforsymbols`

## Scanning

**Done.** `Search.hits`.

- `createFoundList` (22), `foundlist_deinitialize`, `foundlist_getAddress`, `foundlist_getCount` (1), `foundlist_getValue`, `foundlist_initialize` (1)
- FoundList: `Address` (29), `Count` (32), `deinitialize`, `getAddress` (3), `getCount` (4), `getValue`, `initialize` (21), `Value` (7)

**To do.** `Search.hits`.

- FoundList: `getValueList`

**Done.** `Addresses.find` with a `Sig`.

- `AOBScanModuleUnique`

**Done.** `Code.signature`.

- `getUniqueAOB`

**Done.** `Searches`, for `bytes` in all memory, modules included.

- `AOBScan` (22), `AOBScanUnique`

**Done, with limits.** `Searches`. No custom types, binary or saved results.

- `createMemScan` (22), `memscan_firstScan` (1), `memscan_getAttachedFoundlist`, `memscan_getOnlyResult`, `memscan_nextScan`, `memscan_returnOnlyOneResult`, `memscan_waitTillDone` (1)
- MemScan: `firstScan` (21), `FoundList`, `getAttachedFoundlist`, `getOnlyResult`, `newScan`, `nextScan`, `OnlyOneResult`, `OnScanDone`, `Result`, `setOnlyOneResult`, `waitTillDone` (21)

**To do, partly.** `Searches`. No custom types, binary or saved results.

- `getCurrentMemscan`, `memscan_saveCurrentResults`
- MemScan: `getProgress`, `getSavedResultHandler`, `getSavedResultList`, `LastScanType`, `LastScanValue`, `LastScanWasRegionScan`, `OnGuiUpdate`, `OnInitialScanDone`, `saveCurrentResults`, `scan`, `ScanresultFolder`, `terminateScan`

**To do, partly.** `Code.references`.

- `createRipRelativeScanner`
- RIPRelativeScanner: `Address` (29)

## Code

**Done.** `Code.disassemble` and `decode`.

- `createDisassembler` (2), `disassemble` (2), `disassembleBytes`, `getDefaultDisassembler`, `getFunctionRange`, `getInstructionSize`, `getPreviousOpcode`, `splitDisassembledString`
- Disassembler: `disassemble` (2), `getLastDisassembleData` (2), `LastDisassembleData`

**To do.** `Code.disassemble` and `decode`.

- `getVisibleDisassembler`
- Disassembler: `decodeLastParametersToString`

**Done.** CE's numbers to ours, then `Code.assemble`.

- `assemble`

**Done.** Windows' `LoadLibraryW`, through `Code.caller`.

- `injectDLL`, `injectLibrary`

**To do.** Text, written in Lua.

- `generateAOBInjectionScript`, `generateAPIHookScript`, `generateCodeInjectionScript`, `generateFullInjectionScript`, `getNextAllocNumber`

**Done.** Held in Lua, only seen by the table.

- `getComment`, `getHeader`, `setComment`, `setHeader`

**Done, with limits.** `Code.caller`, on a thread of Wraith's. A method takes its object in RCX or ECX.

- `createRemoteThread`, `executeCode`, `executeCodeEx`, `executeCodeExThread`, `executeCodeLocal`, `executeCodeLocalEx`, `executeMethod`, `executeMethodThread`
- RemoteThread: `waitForThread`

**To do.** `Types.caller`, with `Tasks.blocking`.

- `createExecuteCodeExStub`, `createExecuteMethodStub`, `createRemoteExecutor`, `createStubExecutor`
- RemoteExecutor: `executeStub`, `waitTillDoneAndGetResult`

**To do, partly.** `Code.references`. No list of the strings and calls in a module.

- `getDissectCode`
- DissectCode: `addReference`, `clear` (8), `deleteReference`, `dissect`, `getReferencedFunctions`, `getReferencedStrings`, `getReferences`, `loadFromFile`, `saveToFile`

**To do, partly.** Lua, without locking the source.

- `decodeFunction`, `encodeFunction`, `encodeFunctionCompatibilityMode`, `encodeFunctionEx`

**To do, partly.** A manual loader. `injectDLL` does what tables want.

- `getLoadModuleError`, `loadModule`, `loadModuleLocal`
- ModuleLoader: `Exports`

**Later.** Its own commands, called as `autoAssemble` converts.

- `registerAssembler`, `unregisterAssembler`

**Ignored.** Only for its editors.

- `addSnapshotAsComment`, `registerAutoAssemblerPrologue`, `registerAutoAssemblerTemplate`, `registerGlobalDisassembleOverride`, `registerGlobalStructureListUpdateNotification`, `registerSpeedhackCallbacks`, `registerStructureAndElementListCallback`, `registerStructureDissectOverride` (1), `registerStructureDissectOverride2`, `registerStructureNameLookup` (1), `unregisterAutoAssemblerPrologue`, `unregisterAutoAssemblerTemplate`, `unregisterGlobalDisassembleOverride`, `unregisterGlobalStructureListUpdateNotification`, `unregisterSpeedhackCallbacks`, `unregisterStructureAndElementListCallback`, `unregisterStructureDissectOverride` (1), `unregisterStructureDissectOverride2`, `unregisterStructureNameLookup` (1)

**No.** Runs code on one of the game's threads.

- `createAPC`

**No.** C and C# compilers.

- `{$ccode}`, `{$c}`, `addCIncludePath`, `compile`, `compileCS`, `compileCSharp`, `compileFiles`, `compileTCCLib`, `removeCIncludePath`, `setCustomTCCParameters`

**Done.** Lua: memory, scans and names, then code where it goes, with `Code` and `Memory`.

- `autoAssemble`, `autoAssembleCheck`, `registerAutoAssemblerCommand` (2), `unregisterAutoAssemblerCommand` (2)

## Auto assembler

**Done.** Converted.

- `alloc` (54), `aobscan` (11), `aobscanex`, `aobscanmodule` (48), `aobscanregion` (1), `assert` (9), `dealloc` (54), `define` (9), `fullaccess` (2), `globalalloc` (5), `kalloc`, `label` (53), `luacall` (11), `registerlabel` (2), `registersymbol` (53), `sharedalloc`, `unregistersymbol` (52), `{$asm}`, `{$lua}`

**Done.** Converted, unless it copies code whose bytes the table doesn't have.

- `readmem` (29), `reassemble` (11)

**To do.** As `alloc`.

- `allocNX`, `allocXO`

**Later.** Calls Lua from a patch's start.

- `{$luacode}`

**Later.** Structs as offsets.

- `struct`

**Later.** Structured exceptions in asm.

- `{$try}`

**Ignored.** Always so here.

- `{$strict}`

**Done.** Run from its text, as `autoAssemble` does.

- `createthread` (1), `createthreadandwait`, `loadlibrary`, `include`, `loadbinary`

## Mono

**Done.** The script is run from its text.

- `FINDMONOMETHOD`

**To do.** `Managed("...")` for the address.

- `GETMONOSTATICDATA`, `GETMONOSTATICFIELDDATA`

**Done, with limits.** `ManagedRuntime`, in Mono, IL2CPP and CoreCLR. Classes, methods and fields are numbers only these functions know.

- `createMonoThread`, `mono_array_element_size`, `mono_array_new`, `mono_arrayinstance_getCount`, `mono_arrayinstance_getItemAddress`, `mono_class_enumFields` (12), `mono_class_enumMethods` (12), `mono_class_findMethod`, `mono_class_get_type`, `mono_class_getArrayElementClass`, `mono_class_getEnumValues`, `mono_class_getFullName`, `mono_class_getImage`, `mono_class_getName`, `mono_class_getNamespace`, `mono_class_getNestedTypes`, `mono_class_getNestingType`, `mono_class_getParent`, `mono_class_getStaticFieldAddress`, `mono_class_getStaticFieldValue`, `mono_class_getVTable`, `mono_class_isEnum`, `mono_class_isgeneric`, `mono_class_IsPrimitive`, `mono_class_isStruct`, `mono_class_isSubClassOf`, `mono_class_isValueType`, `mono_class_setStaticFieldValue`, `mono_compile_method` (12), `mono_enumAssemblies`, `mono_enumAssembliesOld`, `mono_enumDomains`, `mono_enumImages`, `mono_enumImagesEx`, `mono_field_get_type`, `mono_field_getClass`, `mono_findClass` (12), `mono_findClass2`, `mono_findMethod` (1), `mono_findMethodByDesc`, `mono_findMethodWithParameters`, `mono_getAssemblyNameFromClassName`, `mono_getClassFromMonoType`, `mono_getImageFromAssembly`, `mono_getStaticFieldValue`, `mono_image_enumClasses`, `mono_image_enumClassesEx`, `mono_image_findClass`, `mono_image_findClassSlow`, `mono_image_findMethodByDesc`, `mono_image_get_filename`, `mono_image_get_name`, `mono_invoke_method`, `mono_isil2cpp`, `mono_isValidName`, `mono_method_get_parameters`, `mono_method_getClass`, `mono_method_getFullName`, `mono_method_getName`, `mono_method_getSignature` (12), `mono_new_string`, `mono_object_enumValues`, `mono_object_getClass`, `mono_object_init`, `mono_object_new`, `mono_object_unbox`, `mono_ptr_class_get`, `mono_setStaticFieldValue`, `mono_splitSymbol`, `mono_string_readString`, `mono_type_get_class`, `mono_type_get_ptr_type`, `mono_type_get_type`, `mono_type_getClass`, `mono_type_getFullName`, `mono_type_is_byref`, `monopipe` (1), `monoTypeToVarType`

**To do.** `ManagedRuntime`: images, classes, fields, methods, calls and statics, in Mono, IL2CPP and CoreCLR.

- `mono_class_enumMethodsInMultipleClasses`, `mono_classtype_get_reflectiontype`, `mono_createStructureFromName`, `mono_field_get_value_object`, `mono_getClassFromSystemType`, `mono_image_enumClasses_il2cppfallback`, `mono_invoke`, `mono_isValid`, `mono_method_get_reflectiontype`, `mono_readObject`, `mono_reflectiontype_getType`, `mono_splitClassAndNestedTypeNames`, `mono_splitParameters`, `mono_structfields_getStartOffset`, `mono_writeObject`, `mono_writeVarType`

**To do.** `Managed("...")` for the address.

- `monoAA_FINDMONOMETHOD`, `monoAA_GETMONOSTATICDATA`, `monoAA_GETMONOSTATICFIELDDATA`

**To do, partly.** Its collector can't be run from here.

- `mono_collectGarbage`

**To do, partly.** `System.Type`'s own methods, with `invoke`. IL2CPP games can lack them.

- `mono_class_enumInterfaces`

**To do, partly.** Unity's objects, with `invoke` on its `FindObjectsOfType`. No other class's.

- `mono_class_findInstancesOfClass`, `mono_class_findInstancesOfClassListOnly`

**Needs more of Wraith.** Which object an address is inside.

- `mono_object_findRealStartOfObject`

**Done, with limits.** Only whether it is static.

- `mono_method_getFlags`

**Needs more of Wraith.** A method's IL, or the one an address is in.

- `mono_getILCodeFromMethod`, `mono_getJitInfo`, `mono_image_rva_map`, `mono_method_disassemble`, `mono_method_getHeader`, `mono_methodheader_getILCode`

**Later.** A struct's offsets as constants, as it's converted.

- `GETMONOSTRUCT`, `monoAA_GETMONOSTRUCT`

**Ignored.** Nothing to launch or connect to.

- `USEMONO`, `dotnet_disconnect`, `dotnet_initModuleList`, `LaunchDotNetInterface`, `LaunchMonoDataCollector` (1), `mono_checkifmonoanyhow`, `mono_clearcache`, `mono_connectionmode1`, `mono_connectionmode2`, `mono_free`, `mono_free_method`, `mono_getMonoDatacollectorDLLVersion`, `mono_initialize`, `mono_OnProcessOpened`, `mono_OpenProcessMT`, `mono_purgeDuplicateGlobalStructures`, `mono_reloadGlobalStructures`, `mono_setCurrentDomain`, `mono_setmonolib`, `monoAA_USEMONO`

**No.** Its own windows.

- `dotnet_invoke_method_dialog`, `mono_addressLookupCallback`, `mono_dissect`, `mono_ElementListCallback`, `mono_invoke_method_dialog`, `mono_setMonoMenuItem`, `mono_structureDissectOverrideCallback`, `mono_StructureListCallback`, `mono_structureNameLookupCallback`, `mono_symbolLookupCallback`, `mono_TVCollapsing`, `mono_TVExpanding`

## Dotnet

**To do.** `ManagedRuntime`, as Mono's.

- `dotnet_findDotNetMethodAddress`, `dotnet_getFieldTypeName`, `dotnet_getFieldValue`, `dotnet_getMethodEntryPoint`, `dotnet_getMethodParameters`, `dotnet_getModuleID`, `dotnet_getModuleIDFromClassList`, `dotnet_invoke_method`, `dotnet_readObject`, `dotnet_setFieldValue`, `dotnet_unwrapobject`, `dotnet_wrapobject`, `dotnet_writeObject`, `getDotNetDataCollector`
- DotNetDataCollector: `enumAllObjects`, `enumAllObjectsOfType`, `enumDomains`, `enumModuleList`, `enumTypeDefs`, `getAddressData`, `getMethodParameters`, `getTypeDefData`, `getTypeDefMethods`, `getTypeDefParent`

**To do, partly.** `System.Reflection.Assembly:LoadFrom`, with `invoke`. Not in IL2CPP.

- `dotnet_loadModule`, `dotNetExecuteClassMethod`, `injectDotNetDLL`, `mono_loadAssemblyFromFile`

## Debugger

**Done, with limits.** It goes on once its function ends, and never steps.

- `debug_continueFromBreakpoint`

**Done, with limits.** `Hooks.mid` on code. Not on data, as `Watches` don't call back.

- `debug_setBreakpoint`

**Done.** `Debugger` and `Hooks.mid`.

- `debug_canBreak`, `debug_getBreakpointList`, `debug_getContext`, `debug_isBroken`, `debug_isStepping`, `debug_removeBreakpoint`, `debug_setContext`, `debugger_onBreakpoint`, `debugProcess`, `RAX`

**Done.** `Debugger`.

- `debug_isDebugging` (2)

**To do.** `Debugger`.

- `debug_breakThread`, `debug_getCurrentContextTable`, `getDebugContext`, `setDebugContext`

**Done.** `Debugger.hold`, on each thread that isn't Wraith's.

- `isPaused`, `pause` (12), `unpause` (12)

**To do, partly.** `Cpu` has them, but by value and not by address.

- `debug_addThreadToNoBreakList`, `debug_getXMMPointer`, `debug_removeThreadFromNoBreakList`

**To do, partly.** `Hooks.mid` on code, with the registers. `Watches` on data, which count but don't call back.

- `debug_removeBreakpointByID`, `debug_setBreakpointForThread`

**No.** Branch recording.

- `debug_getLastBranchRecord`, `debug_getMaxLastBranchRecord`, `debug_setLastBranchRecording`

## Timers and threads

**Done.** `Tasks`.

- `checkSynchronize`, `createCriticalSection`, `createEvent`, `createMultiReadExclusiveWriteSynchronizer`, `createNativeThread`, `createNativeThreadNewState`, `createNativeThreadSuspended`, `createSemaphore`, `createThread` (1), `createThreadNewState`, `createThreadSuspended`, `getCurrentThreadID`, `getCurrentThreadObject`, `getTickCount`, `inMainThread`, `processMessages`, `processMessagesPaintOnly`, `queue`, `sleep` (16), `synchronize` (2), `thread_freeOnTerminate`, `thread_synchronize`, `thread_waitfor`, `timer_getEnabled`, `timer_onTimer`, `timer_setEnabled`, `timer_setInterval`
- Thread: `acquire`, `beginRead`, `beginWrite`, `endRead`, `endWrite`, `enter`, `Finished`, `freeOnTerminate`, `leave`, `Name` (16), `queue`, `release`, `resetEvent`, `Result`, `resume`, `setEvent`, `synchronize`, `terminate`, `Terminated`, `tryEnter`, `waitFor`
- Timer: `destroy` (34), `Enabled` (23), `getEnabled`, `getInterval`, `getOnTimer`, `Interval` (29), `OnTimer` (29), `setEnabled`, `setInterval` (2), `setOnTimer`

**To do.** `Tasks`.

- `createTimerInternal`
- Thread: `suspend`

**Done.** `Debugger.threads`.

- `getThreadlist`

**To do, partly.** `_G` only: a table has one Lua state.

- `getGlobalVariable`, `setGlobalVariable`

## Speed

**Done, with limits.** `Speed`, on the game itself, if its engine's plugin can set it.

- `speedhack_getSpeed`, `speedhack_setSpeed`

**To do, partly.** `speedhack_setSpeed`.

- `dbvm_speedhack_setSpeed`

## Messages

**Done.** The log.

- `outputDebugString`, `print` (29)

**Done.** A toast, and the log.

- `showMessage` (19)

**Done.** A window of Wraith's, and the script waits for the answer.

- `inputQuery` (13), `messageDialog` (9), `showSelectionList` (14)

## Strings and files

**Done.** Lua.

- `ansiToUtf8`, `calendarDateToNumber`, `calendarDiffDays`, `calendarNumberToDate`, `clone`, `convertFromUTF8`, `convertToUTF8`, `createRef`, `createStringlist` (26), `destroyRef`, `extractFileExt`, `extractFileName`, `extractFileNameWithoutExt`, `extractFilePath`, `getRef`, `getTimeStamp`, `loadstring`, `stringlist_getCaseSensitive`, `stringlist_getDuplicates`, `stringlist_getSorted`, `stringlist_setCaseSensitive`, `stringlist_setDuplicates`, `stringlist_setSorted`, `strings_add`, `strings_clear`, `strings_delete`, `strings_getCount`, `strings_getString`, `strings_getText`, `strings_indexOf`, `strings_insert`, `strings_loadFromFile`, `strings_remove`, `strings_saveToFile`, `strings_setString`, `strings_setText`, `translate`, `translateID`, `unpack` (1), `utf8ToAnsi` (2)
- Stringlist: `CaseSensitive`, `Duplicates`, `getCaseSensitive`, `getDuplicates`, `getSorted`, `setCaseSensitive`, `setDuplicates`, `setSorted`, `Sorted`
- Strings: `add` (26), `addText`, `beginUpdate`, `clear` (8), `Count` (32), `Data`, `delete` (4), `endUpdate`, `getCount` (4), `getData`, `getString`, `getText`, `indexOf`, `insert` (13), `LineBreak`, `loadFromFile`, `remove` (12), `saveToFile`, `setData`, `setString`, `setText`, `String` (8), `Text` (27)
- math: `ldexp`, `pow`
- string: `endsWith`, `split`, `startsWith`

**To do.** Lua.

- Calendar: `Date`, `getDateLocalFormat`

**Done, with limits.** Lua. The files saved in a table aren't imported yet, so only ones its Lua makes.

- `createFileStream`, `createMemoryStream`, `createStringStream` (2), `tablefile_delete`, `tablefile_getData`, `tablefile_saveToFile`
- Stream: `clear` (8), `copyFrom` (2), `DataString` (2), `loadFromFile`, `loadFromFileNoError`, `Memory` (3), `Position` (2), `read`, `readAnsiString`, `readByte`, `readDouble`, `readDword`, `readFloat`, `readQword` (1), `readString`, `readWord`, `saveToFile`, `saveToFileNoError`, `Size` (10), `write` (14), `writeAnsiString`, `writeByte`, `writeDouble`, `writeDword`, `writeFloat`, `writeQword`, `writeString`, `writeWord`

**Done.** `Files`.

- `deleteFile`, `dofile`, `fileExists`, `getDirectoryList`, `getFileList`, `getFileVersion`, `loadfile`, `loadLuaScriptsFromPath`, `md5file`
- io: `close`, `lines`, `open` (12), `read`, `write`
- os: `remove`, `rename` (12), `tmpname`

**Done.** `Time`, and Windows' UTC clock.

- os: `clock` (1), `date`, `difftime`, `time`

**Done, with limits.** The ones tables ask for, like `USERPROFILE`.

- os: `getenv` (12)

**To do, partly.** The ones tables ask for, like `USERPROFILE`.

- `getUserRegistryEnvironmentVariable`

**No.** An XML reader.

- `createXMLDocument`, `createXMLDocumentFromFile`, `createXMLDocumentFromStream`

**Done.** Read from the plugin's `assets/`.

- `createTableFile` (2), `findTableFile` (4)
- TableFile: `delete` (4), `getData`, `Name` (16), `saveToFile`, `Stream` (4)

## Keys and windows

**Done.** `Input`.

- `convertKeyComboToString`, `createHotkey`, `createHotkeyEx`, `generichotkey_getKeys`, `generichotkey_onHotkey`, `generichotkey_setKeys`, `getMousePos`, `getXBox360ControllerState`, `isKeyPressed`, `shortCutToText`, `textToShortCut`
- GenericHotkey: `DelayBetweenActivate`, `getKeys`, `getOnHotkey`, `Keys` (12), `OnHotkey`, `setKeys`, `setOnHotkey`

**To do.** `Input`.

- `getXBox360ControllerKeyPress`

**Done.** `Windows`, and Windows' own calls.

- `findWindow` (2), `getForegroundWindow`, `getScreenDPI`, `getScreenHeight`, `getScreenWidth`, `getSystemMetrics`, `getWindow`, `getWindowCaption`, `getWindowClassName`, `getWindowlist`, `getWindowProcessID` (2), `getWorkAreaHeight`, `getWorkAreaWidth`

**Done.** Lua.

- `invertColor`

**Done.** `Clipboard`.

- `readFromClipboard`, `writeToClipboard` (2)

**Done, with limits.** `Input.press` and `turn`, while the game is in front.

- `doKeyPress`, `keyDown` (12), `keyUp` (12), `mouse_event`, `setMousePos`

**Done, with limits.** `Input.rumble`, on XInput controllers.

- `setXBox360ControllerVibration`

**Later.** A pixel of the frame, through `Images`.

- `getPixel`, `getScreenCanvas`

## Sound

**Done.** `Audio`.

- `beep` (2), `playSound`

**No.** A module player, and speech.

- `speak`, `speakEnglish`, `xmplayer_isPlaying`, `xmplayer_pause`, `xmplayer_playXM`, `xmplayer_resume`, `xmplayer_stop`
- XMPlayer: `isPlaying`, `pause`, `playXM`, `resume`, `setVolume`, `stop` (1)

## Drawing

**Later.** `Overlay`, drawing on the game.

- `createD3DHook`, `d3dhook_beginUpdate`, `d3dhook_createFontmap`, `d3dhook_createSprite`, `d3dhook_createTextContainer`, `d3dhook_createTexture`, `d3dhook_enableConsole`, `d3dhook_endUpdate`, `d3dhook_fontmap_changeFont`, `d3dhook_fontmap_getTextWidth`, `d3dhook_getHeight`, `d3dhook_getWidth`, `d3dhook_initializeHook`, `d3dhook_onClick`, `d3dhook_onKey`, `d3dhook_renderobject_getAlphablend`, `d3dhook_renderobject_getVisible`, `d3dhook_renderobject_getX`, `d3dhook_renderobject_getY`, `d3dhook_renderobject_getZOrder`, `d3dhook_renderobject_setAlphablend`, `d3dhook_renderobject_setVisible`, `d3dhook_renderobject_setX`, `d3dhook_renderobject_setY`, `d3dhook_renderobject_setZOrder`, `d3dhook_setDisabledZBuffer`, `d3dhook_setMouseClip`, `d3dhook_setWireframeMode`, `d3dhook_sprite_getHeight`, `d3dhook_sprite_getTexture`, `d3dhook_sprite_getWidth`, `d3dhook_sprite_setHeight`, `d3dhook_sprite_setTexture`, `d3dhook_sprite_setWidth`, `d3dhook_textcontainer_getFontMap`, `d3dhook_textcontainer_getText`, `d3dhook_textcontainer_setFontMap`, `d3dhook_textcontainer_setText`, `d3dhook_texture_getHeight`, `d3dhook_texture_getWidth`, `d3dhook_texture_loadTextureByPicture`
- D3DHook: `beginUpdate`, `changeFont`, `createFontmap`, `createSprite`, `createTextContainer`, `createTexture`, `enableConsole`, `endUpdate`, `getTextWidth`, `loadTextureByPicture`

## Forms

**Done.** A control of its old trainers.

- `cheatcomponent_getActive`, `cheatcomponent_getDescription`, `cheatcomponent_getDescriptionLeft`, `cheatcomponent_getEditValue`, `cheatcomponent_getHotkey`, `cheatcomponent_getHotkeyLeft`, `cheatcomponent_setActive`, `cheatcomponent_setDescription`, `cheatcomponent_setDescriptionLeft`, `cheatcomponent_setEditValue`, `cheatcomponent_setHotkey`, `cheatcomponent_setHotkeyLeft`
- CheatComponent: `getActive`, `setActive`

**Done, with limits.** `Ui.Draw`, in a panel's canvas.

- `brush_getColor`, `brush_setColor`, `canvas_copyRect`, `canvas_draw`, `canvas_ellipse`, `canvas_fillRect`, `canvas_floodFill`, `canvas_getBrush`, `canvas_getFont`, `canvas_getHeight`, `canvas_getPen`, `canvas_getPenPosition`, `canvas_getPixel`, `canvas_getTextHeight`, `canvas_getTextWidth`, `canvas_getWidth`, `canvas_gradientFill`, `canvas_line`, `canvas_lineTo`, `canvas_rect`, `canvas_setPenPosition`, `canvas_setPixel`, `canvas_textOut`, `createIcon`, `createImageList`, `createJpeg`, `createPaintBox`, `createPNG`, `createRegion`, `customControl_getCanvas`, `graphic_getHeight`, `graphic_getWidth`, `graphic_setHeight`, `graphic_setWidth`, `graphicControl_getCanvas`, `pen_getColor`, `pen_getWidth`, `pen_setColor`, `pen_setWidth`, `rasterimage_getCanvas`, `rasterimage_getPixelFormat`, `rasterimage_getTransparent`, `rasterimage_getTransparentColor`, `rasterimage_setPixelFormat`, `rasterimage_setTransparent`, `rasterimage_setTransparentColor`, `region_addPolygon`, `region_addRectangle`
- Brush: `Color` (8), `getColor`, `setColor`
- Canvas: `Brush`, `clear` (8), `copyRect`, `draw` (1), `drawFocusRect`, `drawWithMask`, `ellipse`, `fillRect`, `floodFill`, `Font`, `getBrush`, `getClipRect`, `getFont`, `getHeight`, `getPen`, `getPenPosition`, `getPixel`, `getTextHeight`, `getTextWidth`, `getWidth`, `gradientFill`, `Handle`, `Height`, `line` (2), `lineTo`, `moveTo`, `Pen`, `rect`, `roundRect`, `setPenPosition`, `setPixel`, `stretchDraw`, `textOut`, `textRect`, `Width`
- CustomControl: `Canvas` (3), `getCanvas`, `OnPaint`
- Graphic: `getHeight`, `getTransparent`, `getWidth`, `Height`, `loadFromFile`, `saveToFile`, `setHeight`, `setTransparent`, `setWidth`, `Transparent` (1), `Width`
- GraphicControl: `Canvas` (3), `getCanvas`
- ImageList: `add` (26), `Count` (32), `draw` (1), `getBitmap`
- Pen: `Color` (8), `getColor`, `getWidth`, `setColor`, `setWidth`, `Width`
- RasterImage: `Canvas` (3), `getCanvas`, `getPixelFormat`, `getTransparentColor`, `loadFromStream`, `PixelFormat`, `saveToStream`, `setPixelFormat`, `setTransparentColor`, `TransparentColor`
- Region: `addPolygon`, `addRectangle`

**Done.** Every object has them.

- `object_destroy`, `object_getClassName`
- Object: `ClassName`, `destroy` (34), `getClassName`

**Done, with limits.** On a form's menu. Cheat Engine's own aren't here.

- `createMenuItem` (4)

**Done, with limits.** A panel of Wraith's with the same controls.

- `button_getModalResult`, `button_setModalResult`, `checkbox_getAllowGrayed`, `checkbox_getState`, `checkbox_onChange`, `checkbox_setAllowGrayed`, `checkbox_setState`, `collection_clear`, `collection_delete`, `collection_getCount`, `combobox_clear`, `combobox_getCanvas`, `combobox_getItemIndex`, `combobox_getItems`, `combobox_setItemIndex`, `component_findComponentByName`, `component_getComponent`, `component_getComponentCount`, `component_getName`, `component_getOwner`, `component_getTag`, `component_setName`, `component_setTag`, `control_doClick`, `control_getAlign`, `control_getCaption`, `control_getColor`, `control_getEnabled`, `control_getFont`, `control_getParent`, `control_getPopupMenu`, `control_getPosition`, `control_getSize`, `control_getVisible`, `control_onClick`, `control_setAlign`, `control_setCaption`, `control_setColor`, `control_setEnabled`, `control_setParent`, `control_setPopupMenu`, `control_setPosition`, `control_setSize`, `control_setVisible`, `createBitmap`, `createButton`, `createCalendar`, `createCECustomButton`, `createCheckBox`, `createCheckListBox`, `createColorBox`, `createColorDialog`, `createComboBox`, `createEdit`, `createFindDialog`, `createFont`, `createForm`, `createFormFromFile`, `createFormFromStream`, `createGroupBox`, `createImage`, `createLabel`, `createListBox`, `createListView`, `createMainMenu`, `createMemo`, `createOpenDialog`, `createPageControl`, `createPanel`, `createPicture`, `createPopupMenu`, `createProgressBar`, `createRadioGroup`, `createSaveDialog`, `createSelectDirectoryDialog`, `createSplitter`, `createToggleBox`, `createTrackBar`, `createTreeView`, `edit_clear`, `edit_clearSelection`, `edit_copyToClipboard`, `edit_cutToClipboard`, `edit_getOnChange`, `edit_getOnKeyDown`, `edit_getOnKeyPress`, `edit_getOnKeyUp`, `edit_getSelLength`, `edit_getSelStart`, `edit_getSelText`, `edit_onChange`, `edit_onKeyDown`, `edit_onKeyPress`, `edit_onKeyUp`, `edit_pasteFromClipboard`, `edit_select`, `edit_selectAll`, `edit_selectText`, `edit_setOnChange`, `edit_setOnKeyDown`, `edit_setOnKeyPress`, `edit_setOnKeyUp`, `font_getColor`, `font_getName`, `font_getSize`, `font_setColor`, `font_setName`, `font_setSize`, `form_centerScreen`, `form_close`, `form_dragNow`, `form_getDoNotSaveInTable`, `form_getMenu`, `form_hide`, `form_isForegroundWindow`, `form_onClose`, `form_setDoNotSaveInTable`, `form_setMenu`, `form_show`, `form_showModal`, `getMethodProperty`, `getProperty`, `getPropertyList`, `image_getCanvas`, `image_getPicture`, `image_loadImageFromFile`, `image_stretch`, `image_transparent`, `inheritsFromComponent`, `inheritsFromControl`, `inheritsFromObject`, `inheritsFromWinControl`, `listbox_clear`, `listbox_getCanvas`, `listbox_getItemIndex`, `listbox_getItems`, `listbox_setItemIndex`, `listcolumn_getCaption`, `listcolumn_getMaxWidth`, `listcolumn_getMinWidth`, `listcolumn_getWidth`, `listcolumn_setAutosize`, `listcolumn_setCaption`, `listcolumn_setMaxWidth`, `listcolumn_setMinWidth`, `listcolumn_setWidth`, `listcolumns_add`, `listcolumns_getColumn`, `listitem_delete`, `listitem_getCaption`, `listitem_getChecked`, `listitem_getSubItems`, `listitem_setCaption`, `listitem_setChecked`, `listitems_add`, `listitems_clear`, `listitems_getCount`, `listitems_getItem`, `listview_clear`, `listview_getCanvas`, `listview_getColumns`, `listview_getItemIndex`, `listview_getItems`, `listview_setItemIndex`, `memo_append`, `memo_getLines`, `memo_getScrollbars`, `memo_getWantReturns`, `memo_getWantTabs`, `memo_getWordWrap`, `memo_setScrollbars`, `memo_setWantReturns`, `memo_setWantTabs`, `memo_setWordWrap`, `menu_getItems`, `menuItem_add`, `menuItem_delete`, `menuItem_doClick`, `menuItem_getCaption`, `menuItem_getCount`, `menuItem_getItem`, `menuItem_getShortcut`, `menuItem_insert`, `menuItem_onClick`, `menuItem_setCaption`, `menuItem_setShortcut`, `openDialog_execute`, `panel_getAlignment`, `panel_getBevelInner`, `panel_getBevelOuter`, `panel_getBevelWidth`, `panel_getFullRepaint`, `panel_setAlignment`, `panel_setBevelInner`, `panel_setBevelOuter`, `panel_setBevelWidth`, `panel_setFullRepaint`, `picture_assign`, `picture_getBitmap`, `picture_getGraphic`, `picture_getJpeg`, `picture_getPNG`, `picture_loadFromFile`, `picture_loadFromStream`, `progressbar_getMax`, `progressbar_getMin`, `progressbar_getPosition`, `progressbar_setMax`, `progressbar_setMin`, `progressbar_setPosition`, `progressbar_stepBy`, `progressbar_stepIt`, `radiogroup_getColumns`, `radiogroup_getItemIndex`, `radiogroup_getItems`, `radiogroup_getRows`, `radiogroup_onClick`, `radiogroup_setColumns`, `radiogroup_setItemIndex`, `setMethodProperty` (1), `setProperty`, `trackbar_getMax`, `trackbar_getMin`, `trackbar_getPosition`, `trackbar_onChange`, `trackbar_setMax`, `trackbar_setMin`, `trackbar_setPosition`, `wincontrol_canFocus`, `wincontrol_focused`, `wincontrol_getControl`, `wincontrol_getControlAtPos`, `wincontrol_getControlCount`, `wincontrol_onEnter`, `wincontrol_onExit`, `wincontrol_setFocus`, `wincontrol_setShape`
- Button: `getModalResult`, `ModalResult`, `setModalResult`
- Cecustombutton: `startAnimatorTimer`, `stopAnimatorTimer`
- CheckBox: `AllowGrayed`, `getAllowGrayed`, `getOnChange`, `getState`, `OnChange`, `setAllowGrayed`, `setOnChange`, `setState`, `State` (3)
- CheckListBox: `Checked`
- Collection: `clear` (8), `Count` (32), `delete` (4), `getCount` (4), `Items` (16)
- CollectionItem: `DisplayName`, `getDisplayName`, `getID`, `getIndex`, `ID` (6), `Index` (17), `setDisplayName`, `setIndex`
- ComboBox: `Canvas` (3), `clear` (8), `DroppedDown`, `getCanvas`, `getExtraWidth`, `getItemIndex` (1), `getItems`, `ItemIndex`, `Items` (16), `setItemIndex`, `setItems`
- CommonDialog: `execute` (12)
- Component: `Component`, `ComponentByName`, `ComponentCount`, `findComponentByName`, `getComponent`, `getComponentCount`, `getName`, `getOwner`, `getTag`, `Name` (16), `Owner`, `setName`, `setTag`, `Tag`
- Control: `Align`, `bringToFront`, `Caption` (16), `ClientHeight`, `clientToScreen`, `ClientWidth`, `Color` (8), `doClick` (4), `Enabled` (23), `Font`, `getAlign`, `getCaption`, `getColor`, `getEnabled`, `getFont`, `getHeight`, `getLeft`, `getParent`, `getPopupMenu`, `getPosition`, `getRGBColor`, `getSize`, `getTop`, `getVisible`, `getWidth`, `Height`, `Left`, `OnClick` (16), `Parent`, `PopupMenu`, `refresh`, `repaint`, `RGBColor`, `screenToClient`, `sendToBack`, `setAlign`, `setCaption`, `setColor`, `setEnabled`, `setHeight`, `setLeft`, `setOnClick`, `setParent`, `setPopupMenu`, `setPosition`, `setSize`, `setTop`, `setVisible`, `setWidth`, `Top` (1), `update`, `Visible` (17), `Width`
- Edit: `CaretPos`, `clear` (8), `clearSelection`, `copyToClipboard`, `cutToClipboard`, `getOnChange`, `getOnKeyDown`, `getOnKeyPress`, `getOnKeyUp`, `getSelLength`, `getSelStart`, `getSelText`, `OnChange`, `OnKeyDown`, `OnKeyPress`, `OnKeyUp`, `pasteFromClipboard`, `select` (2), `selectAll`, `selectText`, `SelLength`, `SelStart`, `SelText`, `setOnChange`, `setOnKeyDown`, `setOnKeyPress`, `setOnKeyUp`, `SetPasswordChar`
- FileDialog: `Files`
- FindDialog: `Height`, `Left`, `Top` (1), `Width`
- Font: `assign`, `Color` (8), `getColor`, `getName`, `getSize`, `Name` (16), `setColor`, `setName`, `setSize`, `Size` (10)
- Form: `bringToFront`, `centerScreen`, `close` (12), `DoNotSaveInTable`, `dragNow`, `fixDPI`, `FormState`, `getBorderStyle`, `getDoNotSaveInTable`, `getMenu`, `getOnClose`, `hide` (16), `isForegroundWindow`, `loadFormPosition`, `Menu` (4), `ModalResult`, `OnClose` (1), `registerCloseCallback`, `registerCreateCallback`, `registerFirstShowCallback`, `saveCurrentStateAsDesign`, `saveFormPosition`, `setBorderStyle`, `setDoNotSaveInTable`, `setMenu`, `setOnClose`, `show` (14), `showModal` (2), `unregisterCloseCallback`, `unregisterCreateCallback`, `unregisterFirstShowCallback`
- Image: `Canvas` (3), `getCanvas`, `getPicture`, `getStretch`, `getTransparent`, `loadImageFromFile`, `Picture`, `setPicture`, `setStretch`, `setTransparent`, `Stretch`, `Transparent` (1)
- ListBox: `Canvas` (3), `clear` (8), `clearSelection`, `getCanvas`, `getItemIndex` (1), `getItems`, `ItemIndex`, `Items` (16), `selectAll`, `Selected`, `setItemIndex`
- ListColumn: `Autosize`, `Caption` (16), `getAutosize`, `getCaption`, `getMaxWidth`, `getMinWidth`, `getWidth`, `MaxWidth`, `MinWidth`, `setAutosize`, `setCaption`, `setMaxWidth`, `setMinWidth`, `setWidth`, `Width`
- ListColumns: `add` (26), `Column`, `getColumn`, `setColumn`
- ListItem: `Caption` (16), `Checked`, `Data`, `delete` (4), `getCaption`, `getChecked`, `getSubItems`, `ImageIndex`, `Index` (17), `makeVisible`, `Owner`, `Selected`, `setCaption`, `setChecked`, `setSubItems`, `StateIndex`, `SubItems`
- ListItems: `add` (26), `beginUpdate`, `clear` (8), `Count` (32), `endUpdate`, `getCount` (4), `getItem`, `Item` (12), `setItem`
- ListView: `beginUpdate`, `Canvas` (3), `clear` (8), `Columns`, `endUpdate`, `getCanvas`, `getColumns`, `getItemAt`, `getItemIndex` (1), `getItems`, `ItemIndex`, `Items` (16), `Selected`, `setItemIndex`, `setItems`, `TopItem`, `VisibleRowCount`
- Memo: `append`, `getLines`, `getScrollbars`, `getWantReturns`, `getWantTabs`, `getWordWrap`, `Lines` (14), `Scrollbars`, `setLines`, `setScrollbars`, `setWantReturns`, `setWantTabs`, `setWordWrap`, `WantReturns`, `WantTabs`, `WordWrap`
- Menu: `getItems`, `Items` (16)
- Pagecontrol: `addTab`, `Page`, `PageCount`, `TabIndex`, `tabRect`
- Panel: `Alignment` (1), `BevelInner`, `BevelOuter`, `BevelWidth`, `FullRepaint`, `getAlignment`, `getBevelInner`, `getBevelOuter`, `getBevelWidth`, `getFullRepaint`, `setAlignment`, `setBevelInner`, `setBevelOuter`, `setBevelWidth`, `setFullRepaint`
- Picture: `assign`, `Bitmap`, `getBitmap`, `getGraphic`, `getJpeg`, `getPNG`, `Graphic`, `Icon`, `Jpeg`, `loadFromFile`, `loadFromStream`, `PNG`, `saveToFile`
- ProgressBar: `getMax`, `getMin`, `getPosition`, `Max`, `Min` (2), `Position` (2), `setMax`, `setMin`, `setPosition`, `setPosition2`, `stepBy`, `stepIt`
- RadioGroup: `Columns`, `getColumns`, `getItemIndex` (1), `getItems`, `getRows`, `ItemIndex`, `Items` (16), `OnClick` (16), `setColumns`, `setItemIndex`, `setOnClick`
- TrackBar: `getMax`, `getMin`, `getOnChange`, `getPosition`, `Max`, `Min` (2), `OnChange`, `Position` (2), `setMax`, `setMin`, `setOnChange`, `setPosition`
- TreeNode: `AbsoluteIndex`, `add` (26), `collapse`, `Count` (32), `Data`, `delete` (4), `deleteChildren`, `expand`, `Expanded` (1), `getDisplayRect`, `getItems`, `getNextSibling`, `getText`, `HasChildren`, `ImageIndex`, `Index` (17), `Items` (16), `Level`, `makeVisible`, `MultiSelected`, `Parent`, `Selected`, `setText`, `Text` (27), `Visible` (17)
- TreeNodes: `add` (26), `clear` (8), `Count` (32), `getCount` (4), `getItem`, `insert` (13), `insertBehind`, `Item` (12)
- TreeView: `beginUpdate`, `endUpdate`, `fullCollapse`, `fullExpand`, `getItems`, `getSelected`, `Items` (16), `saveToFile`, `Selected`, `setSelected`
- WinControl: `canFocus`, `Control`, `ControlCount`, `DoubleBuffered`, `focused`, `getControl`, `getControlAtPos`, `getControlCount`, `Handle`, `OnEnter`, `OnExit`, `setFocus`, `setLayeredAttributes`, `setOnEnter`, `setOnExit`, `setShape`

**Ignored.** CE's own windows, which tables only hide or own timers with.

- `disassemblerview_getSelectedAddress`, `disassemblerview_onSelectionChange`, `disassemblerview_setSelectedAddress`, `getForm` (2), `getMainForm` (18), `getMemoryViewForm` (12), `hexadecimalview_getTopAddress`, `hexadecimalview_onAddressChange`, `hexadecimalview_onByteSelect`, `hexadecimalview_setTopAddress`, `MainForm` (4), `memoryview_getDisassemblerView`, `memoryview_getHexadecimalView`
- Disassemblerview: `addMarkedAddress`, `clearMarkedAddresses`, `disassembleSelectedFunction`, `isMarkedAddress`, `removeMarkedAddress`

**No.** Editors, trees and diagrams made for its own windows.

- `createClass`, `createComponentClass`, `createDiagram`, `createMarkDownViewer`, `createSynEdit`, `createVirtualStringTree`, `loadFontFromStream`, `unloadLoadedFont`
- Diagram: `addConnection`, `Block`, `createBlock`, `getObjectAt`, `Link`, `loadFromFile`, `loadFromStream`, `saveAsImage`, `saveToFile`, `saveToStream`
- DiagramBlock: `getLinks`, `intersectsWithLine`, `overlapsWith`
- DiagramLink: `addPoint`, `DestinationDescriptor`, `getPointIndexAt`, `hasLinkToBlock`, `OriginDescriptor`, `Points`, `removeAllPoints`, `reset`, `updateSide`
- HeaderSections: `add` (26), `delete` (4), `insert` (13), `Items` (16)
- SynEdit: `CanPaste`, `CanRedo`, `CanUndo`, `CaretX`, `CaretY`, `CharWidth`, `ClearSelection`, `ClearUndo`, `CopyToClipboard`, `CutToClipboard`, `LineHeight`, `MarkTextAsSaved`, `PasteFromClipboard`, `Redo`, `SelectAll`, `SelEnd`, `SelStart`, `SelText`, `Undo`
- VirtualStringTree: `absoluteIndex`, `add` (26), `addChild`, `addToSelection`, `AutoResize`, `beginUpdate`, `Checked`, `clear` (8), `deleteNode`, `deleteSelectedNodes`, `endUpdate`, `enumCheckedNodes`, `enumSelectedNodes`, `Expanded` (1), `FocusedColumn`, `FocusedNode`, `FullRowSelect`, `getFirstChild`, `getNextSibling`, `getNodeData`, `getNodeDataAsInteger`, `getNodeDataPointer`, `getNodeLevel`, `getNodeParent`, `getRootNode`, `HasChildren`, `loadFromFile`, `NodeChildCount`, `NodeHeight`, `NodeIndex`, `NodeParent`, `removeFromSelection`, `saveToFile`, `Selected`, `setNodeData`, `setNodeDataAsInteger`, `Visible` (17)

**No.** Forms are only read.

- `form_printToRasterImage`, `form_saveToFile`
- Form: `printToRasterImage`, `saveToFile`, `saveToStream`

**To do, partly.** A panel of Wraith's with the same controls.

- ListItem: `displayRect`, `displayRectSubItem`

**No.** A menu's `Items` have these.

- Menu: `add` (26), `Caption` (16), `clear` (8), `Count` (32), `delete` (4), `doClick` (4), `getCaption`, `getCount` (4), `getItem`, `getOnClick`, `getShortcut`, `insert` (13), `Item` (12), `Menu` (4), `MenuIndex`, `OnClick` (16), `Parent`, `setCaption`, `setOnClick`, `setShortcut`, `Shortcut`

**No.** Its own objects' memory.

- Object: `fieldAddress`, `methodAddress`, `methodName` (12)

**No.** A misprint in its help.

- TreeView: `loadFromToFile`

## Structures

**To do, partly.** Held in Lua, to read and write through. No window shows one.

- `createStructure`, `createStructureFromName`, `getStructureElementsFromName`, `structure_addElement`, `structure_addToGlobalStructureList`, `structure_autoGuess`, `structure_beginUpdate`, `structure_endUpdate`, `structure_getElement`, `structure_getElementByOffset`, `structure_getElementCount`, `structure_getName`, `structure_getSize`, `structure_removeFromGlobalStructureList`, `structure_setName`, `structureElement_getBytesize`, `structureElement_getChildStruct`, `structureElement_getChildStructStart`, `structureElement_getName`, `structureElement_getOffset`, `structureElement_getOwnerStructure`, `structureElement_getVartype`, `structureElement_setBytesize`, `structureElement_setChildStruct`, `structureElement_setChildStructStart`, `structureElement_setName`, `structureElement_setOffset`, `structureElement_setVartype`
- Structure: `addElement`, `addToGlobalStructureList`, `autoGuess`, `beginUpdate`, `ChildStruct`, `Count` (32), `Element`, `endUpdate`, `fillFromDotNetAddress`, `getBytesize`, `getChildStruct`, `getChildStructStart`, `getElement`, `getElementByOffset`, `getElementByOffsetExact`, `getElementCount`, `getName`, `getOffset`, `getOwnerStructure`, `getSize`, `getValue`, `getValueFromBase`, `getVartype`, `Name` (16), `Offset` (17), `Owner`, `removeFromGlobalStructureList`, `setBytesize`, `setChildStruct`, `setChildStructStart`, `setName`, `setOffset` (2), `setValue`, `setValueFromBase`, `setVartype`, `Size` (10), `Vartype`
- StructureForm: `addColumn`, `addGroup`, `Column`, `focus`, `getSelectedStructElement`, `Group`, `structChange`

**No.** Its structure windows.

- `createStructureForm`, `enumStructureForms`

**Done, with limits.** There are none.

- `getStructure`, `getStructureCount`

## Cheat engine

**Done.** Fixed answers.

- `cheatEngineIs64Bit`, `darkMode`, `getABI`, `getCEName`, `getCEVersion` (9), `getCheatEngineFileVersion`, `getCheatEngineProcessID`, `getCPUCount`, `getFormCount` (2), `getOperatingSystem`, `getPointerSize`, `getSystemArchitecture`, `isAdmin`, `syntaxcheck` (24), `targetIs64Bit`, `targetIsAndroid`, `targetIsArm`, `targetIsRosetta`, `targetIsX86`, `TrainerOrigin`

**To do.** Fixed answers.

- `getProcessAge`

**Done.** The game, already open. Others give nil.

- `getForegroundProcess`, `getOpenedProcessHandle`, `getOpenedProcessID` (4), `getProcessIDFromProcessName` (15), `openProcess` (22), `process` (31)

**Done.** Saved with `Files` in the plugin's data.

- `createTableOption`, `deleteTableOption`, `getTableOption`, `setTableOption`

**Done, with limits.** Its folders are the plugin's data folder.

- `getAutoRunPath`, `getCheatEngineDir`, `getTempFolder`

**To do, partly.** Its folders are the plugin's data folder.

- `getCurrentScriptPath`, `getTranslationFolder`

**Done, with limits.** Only the game.

- `getProcesslist` (1), `onOpenProcess`

**Done, with limits.** Saved with `Files`. None of CE's own settings.

- `getSettings` (1)
- Settings: `getBinaryValue`, `Path`, `setBinaryValue`, `Value` (7)

**Needs more of Wraith.** Merging another table while one runs, through `Importers`.

- `loadTable`, `onTableLoad` (1)

**Ignored.** There's no Cheat Engine to protect, close, save or show.

- `activateProtection`, `closeCE` (2), `createAutoAssemblerForm`, `createLuaEngine`, `createMemoryView`, `createSettingsOption`, `debug_getCurrentDebuggerInterface`, `debug_updateGUI`, `detachIfPossible`, `disableLuaDebug`, `enableDRM`, `enableLuaDebug`, `fuckCheatEngine`, `gc_setActivate`, `gc_setActive`, `gc_setPassive`, `getApplication`, `getAutoAttachList`, `getCEPatreonSessionID`, `getFreezeTimer`, `getHotkeyHandlerThread` (1), `getLuaEngine` (4), `getModulePreference`, `getSettingsForm`, `getSettingsOption`, `getUpdateTimer` (2), `getWriteLog`, `hideAllCEWindows`, `loadPOFile`, `onAutoGuess`, `registerBinUtil`, `registerFormAddNotification`, `registerLuaFunctionHighlight`, `releaseDebugFiles`, `reloadSettingsFromRegistry`, `requireAdmin`, `resetLuaState`, `saveTable`, `setAssemblerMode`, `setGlobalDelayBetweenHotkeyActivation`, `setGlobalKeyPollInterval`, `setModulePreference`, `setPointerSize`, `setProgressState`, `setProgressValue`, `setSettingsOption`, `setSpecialScanOptionsOverride`, `setThreadSafetyCheck` (1), `signTable`, `supportCheatEngine`, `unhideMainCEwindow`, `unregisterFormAddNotification`, `unregisterLuaFunctionHighlight`
- Application: `bringToFront`, `ExeName`, `Icon`, `MainFormOnTaskBar`, `minimize`, `processMessages`, `terminate`, `Title`

## Lua

**Done.** `pcall`.

- `try`

**Done, with limits.** Web pages, with `Api.openLink`. It runs no programs.

- `shellExecute` (5)

**Done, with limits.** `mkdir`, with `Files.makeFolder`. It runs no programs.

- os: `execute` (12)

**To do, partly.** What there is without `debug`.

- debug: `getinfo`, `traceback`

**Ignored.** Nothing to do.

- os: `exit`
- package: `path`

**No.** Runs programs, or code outside the sandbox.

- `broadcastEnvironmentUpdate`, `getFilePart`, `hookWndProc`, `loadPlugin`, `runCommand`, `sendMessage`, `sendMessageTimeout`, `setUserRegistryEnvironmentVariable`, `unhookWndProc`
- io: `popen`
- package: `loadlib`

**No.** Gone from Lua since 5.1.

- `getfenv`, `setfenv`
- table: `getn`

## Java

**No.** Nothing here reads a JVM.

- `USEJAVA`, `java_addToBootstrapClassLoaderPath`, `java_addToSystemClassLoaderPath`, `java_android_decodeObject`, `java_cleanClasslist`, `java_collectGarbage`, `java_compileMethod`, `java_convertTypeStrToReadableString`, `java_createEntryListView`, `java_dereferenceGlobalObjects`, `java_dereferenceLocalObject`, `java_findAllInstancesFromClass`, `java_findFields`, `java_findMethod`, `java_findMethods`, `java_findReferencesToObject`, `java_findWhatWrites`, `java_foundCodeDialog_MoreInfo_OnDestroy`, `java_foundCodeDialogClose`, `java_foundCodeDialogLVDblClick`, `java_getAllClassFields`, `java_getCapabilities`, `java_getClassData`, `java_getClassFields`, `java_getClassMethods`, `java_getClassSignature`, `java_getField`, `java_getFieldDeclaringClass`, `java_getFieldSignature`, `java_getFieldSignatureByObject`, `java_getFieldValuesFromAddress`, `java_getFieldValuesFromObject`, `java_getImplementedInterfaces`, `java_getLoadedClasses`, `java_getMethodDeclaringClass`, `java_getMethodName`, `java_getObjectClass`, `java_getObjectClassName`, `java_getObjectClassNames`, `java_getObjectHandleToAddress`, `java_getSuperClass`, `java_initialize`, `java_invokeMethod`, `java_invokeMethodEx`, `java_MoreInfoDblClick`, `java_OpenProcess`, `java_OpenProcessAfterwards`, `java_parseSignature`, `java_parseSignature_method`, `java_parseSignature_type`, `java_popLocalFrame`, `java_pushLocalFrame`, `java_redefineClassWithCustomClassFile`, `java_redefineClassWithCustomData`, `java_search_finish`, `java_search_getResults`, `java_search_refine`, `java_search_start`, `java_setField`, `java_setFieldValues`, `java_settingsClose`, `java_settingsShow`, `java_StartListeneningForEvents`, `java_stopFindWhatWrites`, `java_writeClassToDisk`

## Databases

**No.** Nothing here has SQL.

- `createODBCConnection`, `createSQLite3Connection`, `createSQLQuery`, `createSQLTransaction`, `setSQLiteLibraryName`
- SQL: `Active` (24), `add` (26), `addParam`, `append`, `AsBoolean`, `AsByteTable`, `AsInteger`, `AsNumber`, `AsString`, `AutoCalcFields`, `BlockReadSize`, `BOF`, `cancel`, `CanModify`, `ChangeCount`, `checkBrowseMode`, `clear` (8), `clearFields`, `close` (12), `closeDataSets`, `commit`, `commitRetaining`, `controlsDisabled`, `Count` (32), `createDB`, `cursorPosChanged`, `DataBase`, `DataType`, `DefaultFields`, `delete` (4), `disableControls`, `dropDB`, `edit`, `enableControls`, `endTransaction`, `EOF`, `execSQL`, `executeDirect`, `fieldByName`, `fieldByNumber`, `FieldCount`, `Fields`, `FieldValues`, `Filter`, `Filtered`, `FilterOptions`, `findField`, `findFirst`, `findLast`, `findNext`, `findPrior`, `first` (3), `Found`, `getFieldNames`, `getInsertID`, `getTableNames`, `indexOf`, `insert` (13), `isEmpty`, `IsNull`, `IsUniDirectional`, `Items` (16), `last` (2), `locate`, `lookup`, `MaxIndexesCount`, `Modified`, `moveBy`, `next`, `open` (14), `paramByName`, `post`, `prepare`, `Prepared`, `prior`, `ReadOnly`, `RecNo`, `RecordCount`, `refresh`, `rollback`, `rollbackRetaining`, `rowsAffected`, `SchemaType`, `Size` (10), `SQLConnection`, `SQLTransaction`, `startTransaction`, `StatementType`, `Text` (27), `Transaction`, `TransactionCount`, `unprepare`, `updateCursorPos`, `updateRecord`, `Value` (7)

## Network

**No.** Scripts have no network.

- `connectToPipe`, `connectToTCPServer`, `createPipe`, `createServerSocket`, `getInternet`, `getMonoPipe`, `openLuaServer`
- Internet: `getURL`, `postURL`
- Pipe: `lock`, `readByte`, `readBytes`, `readDouble`, `readDword`, `readDwords`, `readFloat`, `readIntoStream`, `readQword` (1), `readQwords`, `readString`, `readWideString`, `readWord`, `readWords`, `unlock`, `writeByte`, `writeBytes`, `writeDouble`, `writeDword`, `writeFloat`, `writeFromStream`, `writeQword`, `writeString`, `writeWideString`, `writeWord`
- PipeServer: `acceptConnection`

## Other processes

**No.** Wraith is in the game.

- `closeRemoteHandle`, `connectToCEServer`, `createMachThread`, `createProcess`, `duplicateHandle`, `executeCode_ptrace`, `gdb_break`, `gdb_command`, `gdb_connected`, `gdb_getCurrentInstructionPointer`, `gdb_getcurrentstopreaon`, `gdb_resumefrombreak`, `gdb_setCurrentInstructionPointer`, `gdb_stopped`, `getCEServerInterface`, `getCEServerPath`, `getHandleList`, `getOpenedFileSize`, `isConnectedToCEServer`, `loadCEServerExtension`, `onAPIPointerChange`, `openFileAsProcess`, `registerEXETrainerFeature`, `registerProcessListCallback`, `saveOpenedFile`, `setAPIPointer`, `unregisterEXETrainerFeature`
- CEServer: `createDir`, `deleteFile`, `enumFiles`, `getCurrentPath`, `getFile`, `getFilePermission`, `getOptionList`, `Option`, `putFile`, `removeDir`, `setCurrentPath`, `setFilePermission`

## Kernel

**No.** Its driver, which Wraith doesn't have.

- `allocateKernelMemory`, `createCR3Disassembler`, `dbk_executeKernelMemory`, `dbk_getCR0`, `dbk_getCR3`, `dbk_getCR4`, `dbk_getPEProcess`, `dbk_getPEThread`, `dbk_getPhysicalAddress`, `dbk_initialize`, `dbk_initialized`, `dbk_readMSR`, `dbk_readPhysicalMemory`, `dbk_setSaferPhysicalMemoryScanning`, `dbk_test`, `dbk_useKernelmodeOpenProcess`, `dbk_useKernelmodeProcessMemoryAccess`, `dbk_useKernelmodeQueryMemoryRegions`, `dbk_usePhysicalMemoryAccess`, `dbk_writeMSR`, `dbk_writePhysicalMemory`, `dbk_writesIgnoreWriteProtection`, `dbvm_findCR3`, `dbvm_getCR3`, `dbvm_log_cr3_start`, `dbvm_log_cr3_stop`, `enumMemoryRegionsCR3`, `freeKernelMemory`, `getNextReadablePageCR3`, `getPageInfoCR3`, `getPhysicalAddressCR3`, `lockMemory`, `mapMemory`, `readProcessMemoryCR3`, `restoreSeDebugPrivilege`, `setForceCR3VirtualQueryEx`, `unlockMemory`, `unmapMemory`, `writeProcessMemoryCR3`

**No.** The process block, which nothing asks for.

- `getPEB`

## Dbvm

**No.** Its hypervisor.

- `dbvm_addMemory`, `dbvm_bp_getBrokenThreadEventFull`, `dbvm_bp_getBrokenThreadEventShort`, `dbvm_bp_getBrokenThreadListSize`, `dbvm_bp_getProcessAndThreadIDFromEvent`, `dbvm_bp_resumeBrokenThread`, `dbvm_bp_setBrokenThreadEventFull`, `dbvm_changeregonbp`, `dbvm_cloak_activate`, `dbvm_cloak_deactivate`, `dbvm_cloak_readOriginal`, `dbvm_cloak_writeOriginal`, `dbvm_debug_setSpinlockTimeout`, `dbvm_disableTSCHook`, `dbvm_enableTSCHook`, `dbvm_ept_reset`, `dbvm_get_statistics`, `dbvm_getcpuidlog`, `dbvm_getCR0`, `dbvm_getCR4`, `dbvm_getMemory`, `dbvm_getNMIcount`, `dbvm_hidephysicalmemory`, `dbvm_hidephysicalmemoryall`, `dbvm_initialize`, `dbvm_initialized`, `dbvm_jtagbp`, `dbvm_psod`, `dbvm_raisePMI`, `dbvm_readMSR`, `dbvm_readPhysicalMemory`, `dbvm_registerPlugin`, `dbvm_removechangeregonbp`, `dbvm_setKeys`, `dbvm_setTSCAdjust`, `dbvm_startcpuidlog`, `dbvm_stopcpuidlog`, `dbvm_traceonbp`, `dbvm_traceonbp_getstatus`, `dbvm_traceonbp_remove`, `dbvm_traceonbp_retrievelog`, `dbvm_traceonbp_stoptrace`, `dbvm_ultimap2_hideRangeUsage`, `dbvm_ultimap_getDebugInfo`, `dbvm_watch_disable`, `dbvm_watch_executes`, `dbvm_watch_getstatus`, `dbvm_watch_reads`, `dbvm_watch_retrievelog`, `dbvm_watch_writes`, `dbvm_writeMSR`, `dbvm_writePhysicalMemory`
