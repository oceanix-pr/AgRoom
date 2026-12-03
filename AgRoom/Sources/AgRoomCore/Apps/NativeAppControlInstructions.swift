import Foundation

extension NativeAppGenerator {
    public static let controlInstructions = """
    DSL v6 inherits v1-v5. Use section=example, example=controls for a complete installed native control gallery. Read section=advanced and example=workbench for DSL v7 extensions.
    All earlier node/action contracts still apply. No dynamic code, tool names, file paths or load hooks.
    State, Python inputs and outputs additionally accept bounded JSON types array, object and null.
    Every value is bounded to depth 8, 256 array elements, 64 object keys, 2048 total values and 32KiB encoded for a structured value.
    Persistent drafts still share 64KiB. Keep existing persistent keys and top-level types on updates. Secure/folder fields are transient.
    A state data source is {kind:"state",stateKey:"array-state",columns:{field:"string"|"number"|"bool"},pageSize:20,searchKey:optional string-state}.
    Each array item is an object with a unique string id, optional title/content strings, and EXACTLY the declared scalar columns.
    Use this for editable tables, dynamic options, grids, trees and charts. Script array output can update that array through resultBindings.
    Records sources may declare columns for their extra fields, enabling typed tables. Existing records remain private, revision-checked business data.
    A selection binding can read source.id/title/content or a declared column with its declared type.
    A binding can additionally be {runtime:"busy"} (bool), {runtime:"progress"} (number 0...1), or {row:"field"} (display string, within a grid/list row template).
    New nodes use normal id/type, and the following finite fields. Node textKey and all label/help/message/unit keys are translated in every provided language.
    Input nodes always use textKey/stateKey.
    numberField: number state, configuration {minimum?,maximum?,precision:0...8?,unitKey?}.
    slider: number state, configuration {minimum,maximum,step?,precision?,unitKey?}. minimum < maximum.
    stepper: number state, configuration {minimum?,maximum?,step?,precision?,unitKey?}. Step is positive.
    datePicker: number state in Unix seconds, configuration {minimum?,maximum?,dateComponents?:"date"|"time"|"dateAndTime",timeZone?:IANA identifier}.
    colorPicker: string state containing #RRGGBB or #RRGGBBAA. Native panel supports opacity.
    fontPicker: PostScript font-name string state; configuration.fileStateKey may name a string file-UUID state.
    The user can explicitly copy the selected font file into app attachments after import confirmation, then use that UUID in runPython.fileInputs.
    comboBox: string state with options (translated keys) OR source; supports arbitrary typed text and suggestions.
    searchField: string state, native clear/search UI. A source.searchKey already refreshes search locally.
    secureField: initial empty string, persistent:false. Input stays in memory and is excluded from saved drafts and app exports. Existing API-key Keychain policy applies.
    picker: static options OR source, configuration.pickerStyle:"menu"|"segmented"|"radio". Values are option keys or source row IDs.
    multiPicker: array-of-unique-strings state, options OR source. Native checkboxes hold option keys or source row IDs.
    filesPicker: array-of-file-UUIDs state. filePicker keeps its legacy UUID string.
    filePicker with configuration, and filesPicker, provide direct native import plus existing-app-file selection, clear and URL drops.
    Their configuration supports contentTypes:[UTType identifiers], allowsImport:boolean, directoryKey:optional folder state.
    Imports are bounded to 32 files / 32MiB total, 16MiB each, confirmed and committed as one batch. Preview stores selected bytes in memory.
    runPython.fileInputs may bind this UUID array in v6. context["fileGroups"][input-name] returns the selected frozen files in order, each with id/name/path/byteCount/sha256.
    Single-file inputs keep context["files"]. A run allows 8 named file inputs, 32 files and 32MiB total; no live directory paths are exposed.
    folderPicker: empty string state with persistent:false. Explicit native directory selection yields an opaque window-local token.
    Use that state as directoryKey in file pickers or as exportFile.stateKey to set the file dialog's initial directory. Never turn a token into a path.
    Ordinary input configuration may add required:boolean,minLength,maxLength,helpKey,debounceMilliseconds:0...2000.
    form/groupBox: children. form.configuration.height (80...800) controls its native scroll area. groupBox accepts textKey.
    disclosureGroup: textKey, bool stateKey, children.
    tabs: string stateKey, children with unique IDs and textKey labels. Initial state is a child ID; configuration.height defaults 400.
    splitView: children, configuration.axis:"horizontal"|"vertical", height. Native dividers are user-resizable.
    grid: children, optional source. With source, children are one reusable row template using row bindings.
    Grid configuration has gridColumns:1...8 OR cellWidth:80...800, optional selectionKey (array of selected row IDs).
    list: optional children row template and configuration.selectionKey (array of selected IDs),height.
    outline: source, configuration {parentKey:"parent",selectionKey?,height?}; parent column is string, empty for root.
    Tree IDs and parents must form an acyclic forest of depth at most 16. Parent references must resolve inside the complete displayed source.
    table: source and configuration.columns:[{key,labelKey,width?:60...800,format?:"text"|"number"|"percent"|"date"|"currency",editable?:bool}].
    Native table supports resizing, sorting and optional selectionKey array. Only state/records sources may edit; id is immutable.
    Record edits show confirmation, capture the visible value and recheck the record revision. State-table edits stay local and atomic.
    newRecord/editRecord.fields may map declared extra record columns to matching state fields, in addition to title/content.
    chart: source; configuration {xKey,yKey,seriesKey?,chartStyle?:"bar"|"line"|"area"|"point",height?,columns?:translated column labels}.
    x is string or number; y is number; series is string. Arrays and results stay structured.
    progress/gauge: number binding, textKey?,configuration {total?:positive number,indeterminate?:bool}. runtime.progress reports bounded sequence progress.
    image/pdf/media: string binding referencing an app-file UUID or "artifact:exact-generated-filename", optional configuration.height.
    This directly previews original app attachments and frozen generated results. Images support fit/zoom/pan; PDF navigation stays local; media starts paused.
    webPreview: string binding, configuration {format?:"text"|"html",height?}. It renders inert local content with network, script, forms and external navigation blocked.
    To read an online page, call declared web.fetch with its usual confirmation, then bind returned text into webPreview.
    label: textKey, configuration.icon (SF Symbol).
    button.configuration supports icon,role:"normal"|"destructive"|"cancel",buttonStyle:"bordered"|"prominent"|"borderless",shortcut:single ASCII character,modifiers:["command","shift","option","control"],form:form-node-id.
    The form's visible required/length constraints are checked before that button runs.
    menu/toolbar: children restricted to button,menu,divider. toolbar attaches to the installed native window and appears inline during installation preview.
    Every node may declare contextMenu:[button/menu/divider nodes] with globally unique IDs and the same approved actions.
    sheet/popover: textKey,bool stateKey,children,configuration {height?,messageKey?}. alert uses button children only.
    Open via setState true; dialogs can edit normal fields. Business confirmation is shown inside the active custom sheet/popover.
    Every node may use visibleWhen/enabledWhen:{binding,operation,value?}.
    operations: isTrue/isFalse on bool, isEmpty/isNotEmpty, equals/notEquals with same-typed value binding, greater/less on numbers.
    No arbitrary expressions. Invalid references and unknown properties are rejected.
    Value inputs, tabs and disclosureGroup may declare onChange:action-id (debounced).
    Text/number/combo/search/secure fields may declare onSubmit:action-id; list/table/grid/outline may declare onSelect:action-id.
    Only direct user events trigger these callbacks; script/state results do not recursively dispatch them. No execution on load/install.
    All events use the ordinary action execution and confirmation boundary. Stop/close/space switch revoke pending callbacks.
    sequence additionally accepts local setState/transformState/refresh steps, retaining its 16-step, no-nesting bound.
    New actions: {type:"saveArtifact",value:{literal:"artifact:preview.png"}} copies a generated artifact into app files after confirmation.
    {type:"exportFile",value:file-reference-binding,stateKey?:folder-token-state} opens a native save panel, captures bytes/target and confirms export.
    Export rejects changed targets and unsafe private-space destinations; never place disk paths in the definition or script outputs.
    Preview allows pure local sequences and native input experiments. Business writes, Python, capabilities and exports retain installed-run approval semantics.
    """
}
