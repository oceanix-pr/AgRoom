import Foundation

extension NativeAppGenerator {
    public static let advancedInstructions = """
    DSL v7 inherits v1-v6. Read section=controls first and example=workbench for a validated complete example.
    Use v7 for nested bindings, finite expressions, rich/code/Markdown editors, transactional dialogs, native navigation and auxiliary windows.
    No arbitrary Swift/JavaScript, callbacks on load, filesystem paths, network requests, SQL or native selectors can be embedded.
    All existing size, translation, space and confirmation limits remain. All labels and configuration keys ending Key used as labels require translations.

    BINDINGS AND STATE
    A binding still selects exactly one literal/state/selection/board/row/runtime, or v7 expression/typedRow/event.
    Add path:["object-key","0","nested-key"] (<=8 segments) and fallback:typed JSON value for a missing dynamic path.
    The leaf type is inferred from initial state/literal; dynamic object/array paths require fallback to declare the leaf type.
    Every input may add statePath with an existing nested leaf. stateKey retains its root type and persistence contract.
    A state dataSource may add statePath to select a nested row array, and searchBinding instead of searchKey.
    typedRow:{source:"source-id",field:"column"} preserves scalar column types inside the matching list/grid/outline/navigation row template.
    row remains a string display binding. Runtime adds canUndo/canRedo bool. event bindings are available only during explicit user actions:
    node string; input object {value}; row object {id,title,content,...columns}; selection array; point object {x,y}; text string; number number; checked bool.
    Use fallback for event data that may be absent. Programmatic changes never dispatch user callbacks recursively.
    expression:{operation,arguments:[bindings],fields?:{key:binding}} is finite (depth8, <=64 binding nodes, <=16 arguments, <=32 object fields).
    Numeric add/multiply/minimum/maximum accept >=1 numbers; subtract/divide/remainder/round take two; round's second value is precision0...8; clamp takes number,lower,upper.
    concatenate joins strings; lowercase/uppercase/trim take one string; length takes string/array/object; join takes array-of-strings and separator; sum takes numeric array.
    number converts finite number/string/bool; string formats a value. equals/notEquals compare same types; greater/less compare numbers; contains accepts array+value or string+string.
    all/any take booleans; not takes one bool; choose takes bool,then,else with matching result types; coalesce takes nullable value,fallback. Branches are lazy.
    array builds an array; object takes empty arguments and fields. Results obey normal bounded JSON budgets; invalid arithmetic fails atomically.
    Conditions additionally support all/any/not with conditions:[...], contains, startsWith, endsWith, greaterOrEqual,lessOrEqual.
    A condition tree is <=64 nodes/depth8; not has one child. Leaf conditions retain binding/value.

    INPUTS AND DOCUMENTS
    richTextEditor uses object state {text,runs:[{location,length,font?,foreground?,background?,underline?,strikethrough?}]}.
    Offsets are UTF16 and cannot split a Unicode character. Runs are sorted, nonoverlapping, <=128; text <=24KiB and whole value <=32KiB.
    Native rich formatting, undo and find are supported. Paste/drop imports plain text only. Attachments cannot smuggle external resources.
    codeEditor and markdownEditor use string states. markdown is a read-only string binding. Markdown preview is inert offline HTML.
    configuration.advanced.editor:{language?:plain/json/python/swift/javascript/sql/markdown,showsLineNumbers?,readOnly?,showsPreview?,placeholderKey?,tabWidth?:2/4/8,wraps?}.
    language/line numbers apply to codeEditor; showsPreview applies to markdownEditor; tokenField supports placeholderKey/readOnly only.
    Syntax highlighting does not execute code. Command-Return submits codeEditor if onSubmit exists; Tab inserts bounded spaces.
    tokenField uses an array of unique nonempty strings (<=64, each <=256bytes), with optional translated options OR source suggestions.
    rating uses integer number state, bounds0...10 (defaults0...5), step1.
    rangeSlider uses {lower,upper} numeric object, minimum<maximum (defaults0...100), positive step.
    dateRangePicker uses {start,end} Unix seconds object. minimum/maximum,dateComponents,timeZone match datePicker.
    advanced.date.style:compact/field/graphical adds native calendar presentation; range calendars render start/end.
    fontDescriptor uses {name,size,weight?,bold?,italic?,underline?,strikethrough?,color?,alignment?,lineSpacing?,variations?}.
    size4...288, weight-1...1, color #RRGGBB[AA], alignment leading/center/trailing/justified, spacing0...96.
    variations maps four-character OpenType axis tags to finite values; native selected font exposes available axes and live preview.
    advanced.font:{showsPreview?,allowsVariations?,sampleKey?}. fontPicker remains backward-compatible name-only.
    advanced.number:{style?:decimal/percent/currency/scientific,currencyCode?:3-uppercase-letter ISO code,grouping?:bool} for numeric inputs.
    advanced.validation:{pattern?:email/url/integer/decimal/phone,equalTo?:binding,allowedValues?:[typed values],conditions?:[conditions],messageKey?} adds finite form constraints.
    pathControl uses string file UUID or transient directory token; advanced.file.mode:"file"|"directory". Native path UI never exposes the token as a filesystem path.
    filesPicker may add advanced.file:{recursive?:bool,limit?:1...32}. importDirectory action snapshots the explicitly selected directoryKey token.
    Traversal rejects links, special files, changes, unsafe private directories and over-budget selections; it visits <=512 entries/depth8 and imports <=32 files/32MiB with ordinary batch approval.

    NAVIGATION, LAYOUT, WINDOWS
    zstack/lazyVstack/lazyHstack/scrollView/spacer add finite layout containers. scrollView.configuration has axis,height.
    advanced.layout:{width?,minWidth?,maxWidth?,minHeight?,maxHeight?,padding?,spacing?,alignment?,foreground?,background?,borderColor?,borderWidth?,cornerRadius?,opacity?,fontKey?,fontSize?,fontWeight?,monospaced?,lineLimit?,accessibilityLabelKey?}.
    Colors are hex or primary/secondary/accent/clear; fontKey refers to a fontDescriptor state. Dimensions<=4096; padding/spacing<=80.
    navigationSplitView advanced.navigation.style:"pages" (string state child ID and translated children), "data" (source,string selected row ID,one detail child), or "columns" (2/3 children,no selection state).
    advanced.navigation.sidebarWidth140...500,visibilityKey?:string state all/doubleColumn/detailOnly. configuration.height sets bounded native area.
    Data detail renders matching row context and ordinary selection bindings. Data is still read from the current app/space.
    navigationStack uses an array of child-ID routes (<=8); first child is root. updateState append/set routes navigates; native Back updates the same state.
    window: textKey,bool stateKey initially false,persistent:false,children. Declare only under root layout/group containers, <=8, never nested in windows or repeated row templates.
    advanced.window:{width?,height?,minWidth?,minHeight?,resizable?,inspector?,frameKey?}. Size200...2000; frameKey object {x,y,width,height} preserves bounded on-screen geometry.
    All windows share one fixed-space runtime. Suspension closes them, clears transient presentation and revokes callbacks/approvals. Main window retains manifest geometry.
    badge shows textKey OR number/string binding. link uses textKey/action and invokes the same approved finite actions.

    DIALOG TRANSACTIONS AND COLLECTIONS
    sheet/popover may add advanced.dialog:{keys:[root-state-keys],resultKey?:object state,stepKey?:transient number initially0,onCommit?,onCancel?}.
    Presenter bool is initially false/transient. keys<=16, exclude all presenter/step/result keys. Only listed state is transactional; business writes retain ordinary approval.
    Open via beginDialog or setState true. Opening snapshots keys/editor identity; persistence continues to store pre-dialog values until commit.
    Commit validates visible controls, returns a keyed object to resultKey, closes and invokes onCommit. Cancel/close restores keys/editor identity and undo history, then invokes local-only onCancel.
    stepKey turns 2...8 children into wizard pages with native Previous/Next/Commit/Cancel controls. State effects alone never trigger submission.
    table/list/grid/outline advanced.collection:{insertable?,deletable?,reorderable?,rowHeight?:18...100,visibilityKey?:array,sortKey?:array}.
    Add/delete/reorder operate only on state sources. Deletion requires selectionKey; trees delete selected subtrees. Reordering is local data order and does not reparent tree nodes.
    Drag is limited to this control/runtime. Reordering requires an unfiltered state source and no active native table sort.
    table visibilityKey stores column-key array; sortKey stores <=4 {key,ascending} entries. IDs are immutable; record cell edits retain revision checks/confirmation.
    Collection onChange reports successful local edits; onMove reports actual move and selected IDs. Row menus/double clicks capture the clicked row.

    ACTIONS AND EVENTS
    updateState.advanced.mutations:[{operation,stateKey,path?,value?:binding,id?:binding,index?:binding}] applies <=16 mutations to one candidate atomically.
    Operations set/remove/append/insert/updateRow/deleteRow/moveRow. remove requires nonempty path. Row operations target unique string IDs; updateRow cannot change id; indices are integral and in bounds.
    Every intermediate binding sees prior mutations in that action. Final state/control/draft constraints are validated before commit.
    branch.advanced:{condition,then:[action-ids],otherwise?:[action-ids]} chooses a finite branch. sequence can nest sequence/branch in v7.
    Graphs must be acyclic, depth<=8, expanded path<=64 actions, including dialog commit callbacks. No dynamic action/tool names.
    undo/redo restore bounded local edits (64 entries/2MiB); secure values/directory tokens/presentation state are excluded. resetState returns initial values after validation.
    beginDialog/commitDialog/cancelDialog/focus/importDirectory use advanced:{nodeID:"target"}. Focus targets actual input nodes.
    onFocus/onBlur and focus target text inputs/editors or canvas. onEscape additionally supports collections/navigation. onDoubleClick/onMove are explicit native interaction events. Value onChange is debounced; callbacks are cancelled on hiding, disabling, close or space switch.
    Every external effect still passes the existing action dispatcher and confirmation. There is no automatic load/install execution.
    """
}
