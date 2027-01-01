// The COM side of the UI Automation provider for a terminal pane. What the
// text is and how to move through it is in Accessibility.zig, which the
// ghostty_accessibility_* functions below belong to.
//
// UI Automation calls a provider on its own threads, not on the thread of the
// window, because get_ProviderOptions does not ask for COM threading. Events
// go out from the thread pool. So no window procedure ever waits for a client:
// clients that marshal into the UI thread while it changes the focus deadlock
// it (see WM_GETOBJECT in App.surfaceWndProc).
//
// A program that describes its interface as a tree (OSC 508) has an element
// for each node, under the pane. SemanticTree.zig says what is in them.
#include <windows.h>
#include <uiautomation.h>
#include <new>
#include <type_traits>

// A node of the program's tree. The pane itself is all zeros, and the other
// one without an id speaks for programs without a tree. With an action it is a
// button for one of the node's custom actions.
struct NodeRef {
    UINT32 id, instance, action;
    bool is_pane() const { return id == 0 && instance == 0; }
};

// Offsets into the text of the pane or of a node, in a list that
// Accessibility.zig keeps up to date while the text changes.
struct TextPosition {
    size_t start, end;
    NodeRef ref;
    TextPosition *previous, *next;
};
enum class RangeKind : int { document, selection, caret };

// The same as SemanticTree.Info.
struct NodeInfo {
    enum Flag : UINT32 {
        enabled = 1 << 0,
        focused = 1 << 1,
        focusable = 1 << 2,
        password = 1 << 3,
        required = 1 << 4,
        invalid = 1 << 5,
        dialog = 1 << 6,
        heading = 1 << 7,
        control = 1 << 8,
        invoke = 1 << 9,
        toggle = 1 << 10,
        selection_item = 1 << 11,
        selected = 1 << 12,
        selection = 1 << 13,
        multiselectable = 1 << 14,
        expandable = 1 << 15,
        scroll_item = 1 << 16,
        value = 1 << 17,
        text = 1 << 18,
        range_value = 1 << 19,
        readonly = 1 << 20,
        range_readonly = 1 << 21,
        dismissable = 1 << 22,
        scroll_up = 1 << 23,
        scroll_down = 1 << 24,
        busy = 1 << 25,
    };
    enum Word : INT32 {
        none, toggle_switch, region, alert, log, timer, note, figure, code,
        menu_button, listbox_button, tree_button, grid_button, dialog_button,
    };
    INT32 control_type;
    UINT32 flags;
    INT32 word;
    INT32 orientation;
    INT32 pos, size, level, live, toggle_state, expand_state;
    double num, min, max, step;
    bool is(Flag flag) const { return flags & flag; }
};
enum class NodeString : int { name, help, value, language };

// The same as SemanticTree.Place: a table, or where a cell is in one.
struct NodePlace {
    NodeRef table;
    INT32 rows, cols, row, col, is_table, has_headers;
};
enum class Axis : int { column, row };

extern "C" {
void ghostty_accessibility_destroy(void *state);
void ghostty_accessibility_check(void *state);
BSTR ghostty_accessibility_name(void *state);
BOOL ghostty_accessibility_focused(void *state);
HRESULT ghostty_accessibility_range(void *state, TextPosition *range, RangeKind kind);
HRESULT ghostty_accessibility_range_from_point(void *state, TextPosition *range, double x, double y);
void ghostty_accessibility_range_clone(void *state, TextPosition *range, const TextPosition *from);
void ghostty_accessibility_range_remove(void *state, TextPosition *range);
HRESULT ghostty_accessibility_range_compare(void *state, const TextPosition *a, int a_end, const TextPosition *b, int b_end, int *result);
HRESULT ghostty_accessibility_range_expand(void *state, TextPosition *range, int unit);
HRESULT ghostty_accessibility_range_move(void *state, TextPosition *range, int unit, int count, int *moved);
HRESULT ghostty_accessibility_range_move_endpoint(void *state, TextPosition *range, int end, int unit, int count, int *moved);
HRESULT ghostty_accessibility_range_set_endpoint(void *state, TextPosition *range, int end, const TextPosition *from, int from_end);
HRESULT ghostty_accessibility_range_text(void *state, TextPosition *range, int max, BSTR *text);
HRESULT ghostty_accessibility_range_find(void *state, TextPosition *range, const wchar_t *text, size_t length, BOOL backward, BOOL ignore_case, TextPosition *found);
HRESULT ghostty_accessibility_range_rects(void *state, const TextPosition *range, SAFEARRAY **rects);
HRESULT ghostty_accessibility_range_select(void *state, const TextPosition *range);
void ghostty_accessibility_tree(void *state);
BOOL ghostty_accessibility_has_tree(void *state);
BOOL ghostty_accessibility_tree_replaces_text(void *state);
HRESULT ghostty_accessibility_node_focused(void *state, NodeRef *result);
HRESULT ghostty_accessibility_node_navigate(void *state, NodeRef ref, NavigateDirection direction, NodeRef *result);
HRESULT ghostty_accessibility_node_at(void *state, double x, double y, NodeRef *result);
HRESULT ghostty_accessibility_node_info(void *state, NodeRef ref, NodeInfo *result);
HRESULT ghostty_accessibility_node_string(void *state, NodeRef ref, NodeString which, BSTR *result);
HRESULT ghostty_accessibility_node_rect(void *state, NodeRef ref, double *result);
HRESULT ghostty_accessibility_node_container(void *state, NodeRef ref, NodeRef *result);
HRESULT ghostty_accessibility_node_selection(void *state, NodeRef ref, HRESULT (*add)(void *context, NodeRef ref), void *context);
HRESULT ghostty_accessibility_node_controls(void *state, NodeRef ref, HRESULT (*add)(void *context, NodeRef ref), void *context);
HRESULT ghostty_accessibility_node_place(void *state, NodeRef ref, NodePlace *result);
HRESULT ghostty_accessibility_node_headers(void *state, NodeRef ref, Axis axis, HRESULT (*add)(void *context, NodeRef ref), void *context);
HRESULT ghostty_accessibility_node_cell(void *state, NodeRef ref, UINT32 row, UINT32 col, NodeRef *result);
HRESULT ghostty_accessibility_node_act(void *state, NodeRef ref, const char *action);
HRESULT ghostty_accessibility_node_set_value(void *state, NodeRef ref, const wchar_t *value);
HRESULT ghostty_accessibility_node_set_number(void *state, NodeRef ref, double value);
}

namespace {

// Loaded on the first request of a client, so that a start without one does
// not pay for it. UiaRaiseNotificationEvent needs Windows 10 1709.
struct Api {
    decltype(&UiaReturnRawElementProvider) return_provider;
    decltype(&UiaHostProviderFromHwnd) host_provider;
    decltype(&UiaRaiseAutomationEvent) raise_event;
    decltype(&UiaRaiseAutomationPropertyChangedEvent) raise_property;
    decltype(&UiaRaiseStructureChangedEvent) raise_structure;
    decltype(&UiaRaiseNotificationEvent) raise_notification;
    decltype(&UiaDisconnectProvider) disconnect;
    decltype(&UiaClientsAreListening) clients_listening;
    decltype(&UiaGetReservedNotSupportedValue) not_supported;
} api;

// Called on the UI thread, before the first provider exists.
bool load_api() {
    if (api.return_provider) return true;
    HMODULE dll = LoadLibraryExW(L"uiautomationcore.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!dll) return false;
    auto load = [dll](auto &function, const char *name) {
        function = reinterpret_cast<std::remove_reference_t<decltype(function)>>(
            reinterpret_cast<void *>(GetProcAddress(dll, name)));
        return function != nullptr;
    };
    Api found = {};
    load(found.raise_notification, "UiaRaiseNotificationEvent");
    if (!load(found.host_provider, "UiaHostProviderFromHwnd") ||
        !load(found.raise_event, "UiaRaiseAutomationEvent") ||
        !load(found.raise_property, "UiaRaiseAutomationPropertyChangedEvent") ||
        !load(found.raise_structure, "UiaRaiseStructureChangedEvent") ||
        !load(found.disconnect, "UiaDisconnectProvider") ||
        !load(found.clients_listening, "UiaClientsAreListening") ||
        !load(found.not_supported, "UiaGetReservedNotSupportedValue") ||
        !load(found.return_provider, "UiaReturnRawElementProvider")) return false;
    api = found;
    return true;
}

struct ComApartment {
    HRESULT result = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    ~ComApartment() { if (SUCCEEDED(result)) CoUninitialize(); }
};

HRESULT set_string(VARIANT *result, BSTR text) {
    if (!text) return E_OUTOFMEMORY;
    result->vt = VT_BSTR;
    result->bstrVal = text;
    return S_OK;
}

void set_bool(VARIANT *result, bool value) {
    result->vt = VT_BOOL;
    result->boolVal = value ? VARIANT_TRUE : VARIANT_FALSE;
}

void set_int(VARIANT *result, INT32 value) {
    result->vt = VT_I4;
    result->lVal = value;
}

// Whether the words of Windows are in English, and so can have ours among them.
bool is_english() { return PRIMARYLANGID(GetUserDefaultUILanguage()) == LANG_ENGLISH; }

// The language of a node as Windows numbers it, or 0 if it does not say or
// Windows has no number for it. A language without a country gets the usual one.
HRESULT node_culture(void *state, NodeRef ref, LCID *result) {
    *result = 0;
    BSTR name = nullptr;
    const HRESULT hr = ghostty_accessibility_node_string(state, ref, NodeString::language, &name);
    if (FAILED(hr)) return hr;
    // Without a name it would be the language of no country in particular.
    if (SysStringLen(name) > 0) *result = LocaleNameToLCID(name, 0);
    if (*result == LOCALE_CUSTOM_UNSPECIFIED) *result = 0;
    SysFreeString(name);
    return S_OK;
}

// A vector of one range, or an empty one without a range.
HRESULT range_array(ITextRangeProvider *range, SAFEARRAY **result) {
    *result = SafeArrayCreateVector(VT_UNKNOWN, 0, range ? 1 : 0);
    if (!*result) return E_OUTOFMEMORY;
    LONG index = 0;
    HRESULT hr = range ? SafeArrayPutElement(*result, &index, range) : S_OK;
    if (FAILED(hr)) {
        SafeArrayDestroy(*result);
        *result = nullptr;
    }
    return hr;
}

class Provider final : public IRawElementProviderSimple,
                       public IRawElementProviderFragment,
                       public IRawElementProviderFragmentRoot,
                       public ITextProvider2 {
public:
    Provider(void *state, HWND hwnd) : state(state), hwnd(hwnd) {}

    // The UI thread and the renderer thread use the timer, so it must not
    // be created on demand.
    bool init() {
        timer = CreateThreadpoolTimer(check, this, nullptr);
        tree_timer = CreateThreadpoolTimer(check_tree, this, nullptr);
        return timer && tree_timer;
    }

    void *const state;

    IFACEMETHODIMP QueryInterface(REFIID iid, void **result) override {
        if (!result) return E_INVALIDARG;
        if (iid == __uuidof(IUnknown) || iid == __uuidof(IRawElementProviderSimple))
            *result = static_cast<IRawElementProviderSimple *>(this);
        else if (iid == __uuidof(ITextProvider) || iid == __uuidof(ITextProvider2))
            *result = static_cast<ITextProvider2 *>(this);
        else if (iid == __uuidof(IRawElementProviderFragment))
            *result = static_cast<IRawElementProviderFragment *>(this);
        else if (iid == __uuidof(IRawElementProviderFragmentRoot))
            *result = static_cast<IRawElementProviderFragmentRoot *>(this);
        else {
            *result = nullptr;
            return E_NOINTERFACE;
        }
        AddRef();
        return S_OK;
    }
    IFACEMETHODIMP_(ULONG) AddRef() override { return InterlockedIncrement(&references); }
    IFACEMETHODIMP_(ULONG) Release() override {
        const ULONG left = InterlockedDecrement(&references);
        if (left == 0) delete this;
        return left;
    }

    IFACEMETHODIMP get_ProviderOptions(ProviderOptions *result) override {
        if (!result) return E_INVALIDARG;
        *result = ProviderOptions_ServerSideProvider;
        return S_OK;
    }
    IFACEMETHODIMP GetPatternProvider(PATTERNID id, IUnknown **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        if (id != UIA_TextPatternId && id != UIA_TextPattern2Id) return S_OK;
        // The tree says what is on the screen, so reading both says it twice.
        if (ghostty_accessibility_tree_replaces_text(state)) return S_OK;
        *result = static_cast<ITextProvider2 *>(this);
        AddRef();
        return S_OK;
    }
    // An empty result leaves the property to the host provider of the window.
    IFACEMETHODIMP GetPropertyValue(PROPERTYID id, VARIANT *result) override {
        if (!result) return E_INVALIDARG;
        VariantInit(result);
        switch (id) {
        case UIA_ControlTypePropertyId:
            result->vt = VT_I4;
            result->lVal = UIA_DocumentControlTypeId;
            break;
        case UIA_LocalizedControlTypePropertyId:
            result->bstrVal = SysAllocString(L"terminal");
            if (!result->bstrVal) return E_OUTOFMEMORY;
            result->vt = VT_BSTR;
            break;
        case UIA_NamePropertyId:
            result->bstrVal = ghostty_accessibility_name(state);
            if (!result->bstrVal) return E_OUTOFMEMORY;
            result->vt = VT_BSTR;
            break;
        case UIA_IsKeyboardFocusablePropertyId:
        case UIA_IsControlElementPropertyId:
        case UIA_IsContentElementPropertyId:
            set_bool(result, true);
            break;
        // JAWS calls the pane unavailable without this.
        case UIA_IsEnabledPropertyId: set_bool(result, IsWindowEnabled(hwnd)); break;
        case UIA_HasKeyboardFocusPropertyId: {
            NodeRef focused;
            if (ghostty_accessibility_node_focused(state, &focused) == S_OK) set_bool(result, false);
            break;
        }
        }
        return S_OK;
    }
    IFACEMETHODIMP get_HostRawElementProvider(IRawElementProviderSimple **result) override {
        if (!result) return E_INVALIDARG;
        return api.host_provider(hwnd, result);
    }

    // The window is around the pane, and gives it its runtime ID.
    IFACEMETHODIMP Navigate(NavigateDirection direction, IRawElementProviderFragment **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        if (direction != NavigateDirection_FirstChild && direction != NavigateDirection_LastChild) return S_OK;
        NodeRef child;
        const HRESULT hr = ghostty_accessibility_node_navigate(state, {}, direction, &child);
        return hr == S_OK ? fragment_of(child, result) : FAILED(hr) ? hr : S_OK;
    }
    IFACEMETHODIMP GetRuntimeId(SAFEARRAY **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        return S_OK;
    }
    IFACEMETHODIMP get_BoundingRectangle(UiaRect *result) override {
        if (!result) return E_INVALIDARG;
        *result = {};
        RECT client;
        POINT origin = {};
        if (!GetClientRect(hwnd, &client) || !ClientToScreen(hwnd, &origin)) return UIA_E_ELEMENTNOTAVAILABLE;
        *result = {static_cast<double>(origin.x), static_cast<double>(origin.y),
                   static_cast<double>(client.right), static_cast<double>(client.bottom)};
        return S_OK;
    }
    IFACEMETHODIMP GetEmbeddedFragmentRoots(SAFEARRAY **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        return S_OK;
    }
    IFACEMETHODIMP SetFocus() override { return S_OK; } // UI Automation focuses the window.
    IFACEMETHODIMP get_FragmentRoot(IRawElementProviderFragmentRoot **result) override {
        if (!result) return E_INVALIDARG;
        AddRef();
        *result = this;
        return S_OK;
    }
    // Without a result it is the pane itself.
    IFACEMETHODIMP ElementProviderFromPoint(double x, double y, IRawElementProviderFragment **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        NodeRef found;
        const HRESULT hr = ghostty_accessibility_node_at(state, x, y, &found);
        return hr == S_OK ? fragment_of(found, result) : FAILED(hr) ? hr : S_OK;
    }
    // UI Automation asks this when the window gets the focus, and tells clients
    // nothing without a result.
    IFACEMETHODIMP GetFocus(IRawElementProviderFragment **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        NodeRef focused;
        if (ghostty_accessibility_node_focused(state, &focused) == S_OK) return fragment_of(focused, result);
        return ghostty_accessibility_focused(state) ? fragment_of({}, result) : S_OK;
    }

    // The element for a node or for the pane, with a reference for the caller.
    // Null when out of memory.
    IRawElementProviderSimple *element_of(NodeRef ref);
    HRESULT fragment_of(NodeRef ref, IRawElementProviderFragment **result);
    // The text of the pane or of a node.
    HRESULT range_of(RangeKind kind, NodeRef ref, ITextRangeProvider **result);
    HRESULT array_of(RangeKind kind, NodeRef ref, SAFEARRAY **result);
    HRESULT range_at(UiaPoint point, NodeRef ref, ITextRangeProvider **result);

    IFACEMETHODIMP GetSelection(SAFEARRAY **result) override {
        return array_of(RangeKind::selection, {}, result);
    }
    // The text is what the viewport shows, so all of it is visible.
    IFACEMETHODIMP GetVisibleRanges(SAFEARRAY **result) override {
        return array_of(RangeKind::document, {}, result);
    }
    IFACEMETHODIMP RangeFromChild(IRawElementProviderSimple *, ITextRangeProvider **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        return E_INVALIDARG; // No part of the text is a child element.
    }
    IFACEMETHODIMP RangeFromPoint(UiaPoint point, ITextRangeProvider **result) override {
        return range_at(point, {}, result);
    }
    IFACEMETHODIMP get_DocumentRange(ITextRangeProvider **result) override {
        return range_of(RangeKind::document, {}, result);
    }
    IFACEMETHODIMP get_SupportedTextSelection(SupportedTextSelection *result) override {
        if (!result) return E_INVALIDARG;
        *result = SupportedTextSelection_Single;
        return S_OK;
    }
    IFACEMETHODIMP RangeFromAnnotation(IRawElementProviderSimple *, ITextRangeProvider **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        return E_INVALIDARG;
    }
    IFACEMETHODIMP GetCaretRange(BOOL *active, ITextRangeProvider **result) override {
        if (!active) return E_INVALIDARG;
        *active = ghostty_accessibility_focused(state);
        return range_of(RangeKind::caret, {}, result);
    }

    // The callbacks hold a reference, since the pane can close before they run.
    // These can also bring the time forward. Then the earlier one does not
    // run, so its reference has to go.
    void schedule_check(DWORD delay_ms) {
        AddRef();
        FILETIME time = after(delay_ms);
        if (SetThreadpoolTimerEx(timer, &time, 0, 0)) Release();
    }
    void schedule_tree(DWORD delay_ms) {
        AddRef();
        FILETIME time = after(delay_ms);
        if (SetThreadpoolTimerEx(tree_timer, &time, 0, 0)) Release();
    }
    void submit(PTP_SIMPLE_CALLBACK callback) {
        AddRef();
        if (!TrySubmitThreadpoolCallback(callback, this, nullptr)) Release();
    }
    static void CALLBACK focus_changed(PTP_CALLBACK_INSTANCE, void *context) {
        auto *self = static_cast<Provider *>(context);
        {
            ComApartment apartment;
            // Focus can have moved on since.
            // With a tree, one of its nodes has it.
            if (ghostty_accessibility_focused(self->state) && !ghostty_accessibility_has_tree(self->state))
                api.raise_event(self, UIA_AutomationFocusChangedEventId);
        }
        self->Release();
    }
    static void CALLBACK disconnect(PTP_CALLBACK_INSTANCE, void *context) {
        auto *self = static_cast<Provider *>(context);
        {
            ComApartment apartment;
            api.disconnect(self);
        }
        self->Release();
    }

private:
    ~Provider() {
        if (timer) CloseThreadpoolTimer(timer);
        if (tree_timer) CloseThreadpoolTimer(tree_timer);
        ghostty_accessibility_destroy(state);
    }
    static void CALLBACK check(PTP_CALLBACK_INSTANCE, void *context, PTP_TIMER) {
        auto *self = static_cast<Provider *>(context);
        {
            ComApartment apartment;
            ghostty_accessibility_check(self->state);
        }
        self->Release();
    }
    static void CALLBACK check_tree(PTP_CALLBACK_INSTANCE, void *context, PTP_TIMER) {
        auto *self = static_cast<Provider *>(context);
        {
            ComApartment apartment;
            ghostty_accessibility_tree(self->state);
        }
        self->Release();
    }
    static FILETIME after(DWORD delay_ms) {
        LARGE_INTEGER due;
        due.QuadPart = -static_cast<LONGLONG>(delay_ms) * 10000;
        return {due.LowPart, static_cast<DWORD>(due.HighPart)};
    }

    LONG references = 1;
    const HWND hwnd;
    PTP_TIMER timer = nullptr;
    PTP_TIMER tree_timer = nullptr;
};

// Identifies a TextRange among the ranges that clients pass back.
const GUID IID_GhosttyTextRange = {0x6f2b0a1e, 0x53c7, 0x4b1d, {0x9d, 0x5e, 0x20, 0x4c, 0x8e, 0x71, 0x3a, 0xb6}};

class TextRange final : public ITextRangeProvider {
public:
    TextRange(Provider *provider, NodeRef ref) : provider(provider), state(provider->state) {
        position.ref = ref;
        provider->AddRef();
    }

    TextPosition position = {};

    IFACEMETHODIMP QueryInterface(REFIID iid, void **result) override {
        if (!result) return E_INVALIDARG;
        if (iid != __uuidof(IUnknown) && iid != __uuidof(ITextRangeProvider) && iid != IID_GhosttyTextRange) {
            *result = nullptr;
            return E_NOINTERFACE;
        }
        *result = this;
        AddRef();
        return S_OK;
    }
    IFACEMETHODIMP_(ULONG) AddRef() override { return InterlockedIncrement(&references); }
    IFACEMETHODIMP_(ULONG) Release() override {
        const ULONG left = InterlockedDecrement(&references);
        if (left == 0) delete this;
        return left;
    }

    IFACEMETHODIMP Clone(ITextRangeProvider **result) override {
        if (!result) return E_INVALIDARG;
        auto *range = new (std::nothrow) TextRange(provider, position.ref);
        *result = range;
        if (!range) return E_OUTOFMEMORY;
        ghostty_accessibility_range_clone(state, &range->position, &position);
        return S_OK;
    }
    IFACEMETHODIMP Compare(ITextRangeProvider *range, BOOL *result) override {
        if (!result) return E_INVALIDARG;
        *result = FALSE;
        int start = 0, end = 0;
        HRESULT hr = CompareEndpoints(TextPatternRangeEndpoint_Start, range, TextPatternRangeEndpoint_Start, &start);
        if (SUCCEEDED(hr)) hr = CompareEndpoints(TextPatternRangeEndpoint_End, range, TextPatternRangeEndpoint_End, &end);
        if (SUCCEEDED(hr)) *result = start == 0 && end == 0;
        return hr;
    }
    IFACEMETHODIMP CompareEndpoints(TextPatternRangeEndpoint endpoint, ITextRangeProvider *range,
                                    TextPatternRangeEndpoint target, int *result) override {
        if (!result) return E_INVALIDARG;
        Own other(this, range);
        if (!other.range) return E_INVALIDARG;
        return ghostty_accessibility_range_compare(state, &position, endpoint, &other.range->position, target, result);
    }
    IFACEMETHODIMP ExpandToEnclosingUnit(TextUnit unit) override {
        return ghostty_accessibility_range_expand(state, &position, unit);
    }
    // Text attributes, such as colors, are not exposed, other than whether
    // the user can type in a field, and its language.
    IFACEMETHODIMP FindAttribute(TEXTATTRIBUTEID, VARIANT, BOOL, ITextRangeProvider **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        return S_OK;
    }
    IFACEMETHODIMP FindText(BSTR text, BOOL backward, BOOL ignore_case, ITextRangeProvider **result) override {
        if (!result || !text) return E_INVALIDARG;
        *result = nullptr;
        auto *range = new (std::nothrow) TextRange(provider, position.ref);
        if (!range) return E_OUTOFMEMORY;
        const HRESULT hr = ghostty_accessibility_range_find(state, &position, text, SysStringLen(text),
                                                            backward, ignore_case, &range->position);
        if (hr == S_OK) *result = range;
        else range->Release();
        return FAILED(hr) ? hr : S_OK; // S_FALSE: not found.
    }
    IFACEMETHODIMP GetAttributeValue(TEXTATTRIBUTEID id, VARIANT *result) override {
        if (!result) return E_INVALIDARG;
        VariantInit(result);
        if (id == UIA_IsReadOnlyAttributeId && !position.ref.is_pane()) {
            NodeInfo info;
            const HRESULT hr = ghostty_accessibility_node_info(state, position.ref, &info);
            if (SUCCEEDED(hr)) set_bool(result, info.is(NodeInfo::readonly));
            return hr;
        }
        if (id == UIA_CultureAttributeId && !position.ref.is_pane()) {
            LCID culture;
            const HRESULT hr = node_culture(state, position.ref, &culture);
            if (FAILED(hr)) return hr;
            if (culture) {
                set_int(result, culture);
                return S_OK;
            }
        }
        const HRESULT hr = api.not_supported(&result->punkVal);
        if (SUCCEEDED(hr)) result->vt = VT_UNKNOWN;
        return hr;
    }
    IFACEMETHODIMP GetBoundingRectangles(SAFEARRAY **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        return ghostty_accessibility_range_rects(state, &position, result);
    }
    IFACEMETHODIMP GetEnclosingElement(IRawElementProviderSimple **result) override {
        if (!result) return E_INVALIDARG;
        *result = provider->element_of(position.ref);
        return *result ? S_OK : E_OUTOFMEMORY;
    }
    IFACEMETHODIMP GetText(int max, BSTR *result) override {
        if (!result || max < -1) return E_INVALIDARG;
        *result = nullptr;
        return ghostty_accessibility_range_text(state, &position, max, result);
    }
    IFACEMETHODIMP Move(TextUnit unit, int count, int *result) override {
        if (!result) return E_INVALIDARG;
        return ghostty_accessibility_range_move(state, &position, unit, count, result);
    }
    IFACEMETHODIMP MoveEndpointByUnit(TextPatternRangeEndpoint endpoint, TextUnit unit, int count, int *result) override {
        if (!result) return E_INVALIDARG;
        return ghostty_accessibility_range_move_endpoint(state, &position, endpoint, unit, count, result);
    }
    IFACEMETHODIMP MoveEndpointByRange(TextPatternRangeEndpoint endpoint, ITextRangeProvider *range,
                                       TextPatternRangeEndpoint target) override {
        Own other(this, range);
        if (!other.range) return E_INVALIDARG;
        return ghostty_accessibility_range_set_endpoint(state, &position, endpoint, &other.range->position, target);
    }
    // Clients can read the selection of the terminal but not change it. A
    // program can let them change that of a field.
    IFACEMETHODIMP Select() override {
        return position.ref.is_pane() ? UIA_E_NOTSUPPORTED : ghostty_accessibility_range_select(state, &position);
    }
    IFACEMETHODIMP AddToSelection() override { return UIA_E_INVALIDOPERATION; }
    IFACEMETHODIMP RemoveFromSelection() override { return UIA_E_INVALIDOPERATION; }
    IFACEMETHODIMP ScrollIntoView(BOOL) override { return S_OK; } // All of the text is in view.
    IFACEMETHODIMP GetChildren(SAFEARRAY **result) override {
        if (!result) return E_INVALIDARG;
        return range_array(nullptr, result);
    }

private:
    ~TextRange() {
        ghostty_accessibility_range_remove(state, &position);
        provider->Release();
    }

    // Another range, if it is one of the same pane.
    struct Own {
        TextRange *range = nullptr;
        Own(TextRange *self, ITextRangeProvider *other) {
            void *found = nullptr;
            if (!other || FAILED(other->QueryInterface(IID_GhosttyTextRange, &found))) return;
            range = static_cast<TextRange *>(found);
            if (range->provider == self->provider) return;
            range->Release();
            range = nullptr;
        }
        ~Own() { if (range) range->Release(); }
    };

    LONG references = 1;
    Provider *const provider;
    void *const state;
};

HRESULT Provider::range_of(RangeKind kind, NodeRef ref, ITextRangeProvider **result) {
    if (!result) return E_INVALIDARG;
    *result = nullptr;
    auto *range = new (std::nothrow) TextRange(this, ref);
    if (!range) return E_OUTOFMEMORY;
    const HRESULT hr = ghostty_accessibility_range(state, &range->position, kind);
    if (SUCCEEDED(hr)) *result = range;
    else range->Release();
    return hr;
}

HRESULT Provider::array_of(RangeKind kind, NodeRef ref, SAFEARRAY **result) {
    if (!result) return E_INVALIDARG;
    *result = nullptr;
    ITextRangeProvider *range = nullptr;
    HRESULT hr = range_of(kind, ref, &range);
    if (FAILED(hr)) return hr;
    hr = range_array(range, result);
    range->Release();
    return hr;
}

HRESULT Provider::range_at(UiaPoint point, NodeRef ref, ITextRangeProvider **result) {
    if (!result) return E_INVALIDARG;
    *result = nullptr;
    auto *range = new (std::nothrow) TextRange(this, ref);
    if (!range) return E_OUTOFMEMORY;
    const HRESULT hr = ghostty_accessibility_range_from_point(state, &range->position, point.x, point.y);
    if (SUCCEEDED(hr)) *result = range;
    else range->Release();
    return hr;
}

// A node of the program's tree. It keeps nothing about the node but its name,
// so it can be made whenever a client asks for one. UI Automation tells from
// the runtime ID that two of them are the same element. All calls fail with
// UIA_E_ELEMENTNOTAVAILABLE once the node is gone.
class Node final : public IRawElementProviderSimple2,
                   public IRawElementProviderFragment,
                   public IInvokeProvider,
                   public IToggleProvider,
                   public ISelectionItemProvider,
                   public ISelectionProvider,
                   public IExpandCollapseProvider,
                   public IScrollItemProvider,
                   public IValueProvider,
                   public IGridProvider,
                   public ITableProvider,
                   public IGridItemProvider,
                   public ITableItemProvider {
public:
    Node(Provider *provider, NodeRef ref) : provider(provider), state(provider->state), ref(ref) { provider->AddRef(); }

    Provider *const provider;
    void *const state;
    const NodeRef ref;

    HRESULT info(NodeInfo *result) const { return ghostty_accessibility_node_info(state, ref, result); }
    HRESULT act(const char *action) const { return ghostty_accessibility_node_act(state, ref, action); }
    // One yes or no about the node.
    HRESULT flag(NodeInfo::Flag which, BOOL *result) const {
        if (!result) return E_INVALIDARG;
        NodeInfo found;
        const HRESULT hr = info(&found);
        *result = SUCCEEDED(hr) && found.is(which);
        return hr;
    }

    IFACEMETHODIMP QueryInterface(REFIID iid, void **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        if (iid == __uuidof(IUnknown)) *result = static_cast<IRawElementProviderSimple *>(this);
        else if (!(find<IRawElementProviderSimple>(iid, result) || find<IRawElementProviderSimple2>(iid, result) ||
                   find<IRawElementProviderFragment>(iid, result) || find<IInvokeProvider>(iid, result) || find<IToggleProvider>(iid, result) ||
                   find<ISelectionItemProvider>(iid, result) || find<ISelectionProvider>(iid, result) ||
                   find<IExpandCollapseProvider>(iid, result) || find<IScrollItemProvider>(iid, result) ||
                   find<IValueProvider>(iid, result) || find<IGridProvider>(iid, result) ||
                   find<ITableProvider>(iid, result) || find<IGridItemProvider>(iid, result) ||
                   find<ITableItemProvider>(iid, result))) return E_NOINTERFACE;
        AddRef();
        return S_OK;
    }
    IFACEMETHODIMP_(ULONG) AddRef() override { return InterlockedIncrement(&references); }
    IFACEMETHODIMP_(ULONG) Release() override {
        const ULONG left = InterlockedDecrement(&references);
        if (left == 0) delete this;
        return left;
    }

    IFACEMETHODIMP get_ProviderOptions(ProviderOptions *result) override {
        if (!result) return E_INVALIDARG;
        *result = ProviderOptions_ServerSideProvider;
        return S_OK;
    }
    IFACEMETHODIMP get_HostRawElementProvider(IRawElementProviderSimple **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        return S_OK;
    }
    IFACEMETHODIMP GetPatternProvider(PATTERNID id, IUnknown **result) override;
    IFACEMETHODIMP GetPropertyValue(PROPERTYID id, VARIANT *result) override {
        if (!result) return E_INVALIDARG;
        VariantInit(result);
        switch (id) {
        case UIA_NamePropertyId: return string(NodeString::name, result);
        case UIA_HelpTextPropertyId: return string(NodeString::help, result);
        case UIA_ClassNamePropertyId: return set_string(result, SysAllocString(L"SemanticNode"));
        // Lets tests and other tools find the program's nodes.
        case UIA_AutomationIdPropertyId: {
            wchar_t text[32];
            if (ref.action) wsprintfW(text, L"osc508-%u-action-%u", ref.id, ref.action);
            else wsprintfW(text, L"osc508-%u", ref.id);
            return set_string(result, SysAllocString(text));
        }
        }

        NodeInfo info;
        const HRESULT hr = this->info(&info);
        if (FAILED(hr)) return hr;
        switch (id) {
        case UIA_ControlTypePropertyId: set_int(result, info.control_type); break;
        // A switch is a button that can be toggled, with the words that Windows
        // uses for its own switches. The others are groups or text, with the words
        // that browsers use, and a button that opens something says so. Browsers say
        // that in AriaProperties, but with haspopup there, JAWS no longer says when
        // the button is expanded or collapsed. Everything else keeps the words of UI
        // Automation, and so do these where those aren't in English.
        case UIA_LocalizedControlTypePropertyId: {
            static const wchar_t *const words[] = {nullptr, L"toggle switch", L"region", L"alert", L"log", L"timer", L"note", L"figure", L"code",
                L"menu button", L"button, opens list", L"button, opens tree", L"button, opens grid", L"button, opens dialog"};
            static_assert(ARRAYSIZE(words) == NodeInfo::dialog_button + 1);
            if (info.word != NodeInfo::none && is_english())
                return set_string(result, SysAllocString(words[info.word]));
            break;
        }
        // UI Automation has no property for whether an element is busy. Browsers say it
        // in AriaProperties, but NVDA, JAWS and Narrator do not say it from there, and another one
        // in there kept JAWS from saying whether a button is expanded.
        case UIA_ItemStatusPropertyId:
            if (info.is(NodeInfo::busy) && is_english()) return set_string(result, SysAllocString(L"busy"));
            break;
        case UIA_CulturePropertyId: {
            LCID culture;
            const HRESULT found = node_culture(state, ref, &culture);
            if (FAILED(found)) return found;
            if (culture) set_int(result, culture);
            break;
        }
        case UIA_ControllerForPropertyId: {
            SAFEARRAY *controls = nullptr;
            const HRESULT found = elements(&controls, [this](auto add, void *context) {
                return ghostty_accessibility_node_controls(state, ref, add, context);
            });
            if (FAILED(found)) return found;
            LONG last = -1;
            if (FAILED(SafeArrayGetUBound(controls, 1, &last)) || last < 0) {
                SafeArrayDestroy(controls);
                break;
            }
            result->vt = VT_UNKNOWN | VT_ARRAY;
            result->parray = controls;
            break;
        }
        // A region is a place to jump to. A custom landmark needs a word, and
        // Windows has none for it in any language.
        case UIA_LandmarkTypePropertyId: if (info.word == NodeInfo::region) set_int(result, UIA_CustomLandmarkTypeId); break;
        case UIA_LocalizedLandmarkTypePropertyId:
            if (info.word == NodeInfo::region) return set_string(result, SysAllocString(L"region"));
            break;
        case UIA_IsControlElementPropertyId:
        case UIA_IsContentElementPropertyId: set_bool(result, info.is(NodeInfo::control)); break;
        case UIA_IsEnabledPropertyId: set_bool(result, info.is(NodeInfo::enabled)); break;
        case UIA_IsKeyboardFocusablePropertyId: set_bool(result, info.is(NodeInfo::focusable)); break;
        case UIA_HasKeyboardFocusPropertyId: set_bool(result, info.is(NodeInfo::focused)); break;
        case UIA_IsPasswordPropertyId: set_bool(result, info.is(NodeInfo::password)); break;
        case UIA_IsRequiredForFormPropertyId: set_bool(result, info.is(NodeInfo::required)); break;
        case UIA_IsDataValidForFormPropertyId: set_bool(result, !info.is(NodeInfo::invalid)); break;
        case UIA_IsDialogPropertyId: set_bool(result, info.is(NodeInfo::dialog)); break;
        case UIA_LiveSettingPropertyId: set_int(result, info.live); break;
        case UIA_OrientationPropertyId: if (info.orientation != OrientationType_None) set_int(result, info.orientation); break;
        case UIA_PositionInSetPropertyId: if (info.pos > 0) set_int(result, info.pos); break;
        case UIA_SizeOfSetPropertyId: if (info.size > 0) set_int(result, info.size); break;
        case UIA_LevelPropertyId: if (info.level > 0) set_int(result, info.level); break;
        case UIA_HeadingLevelPropertyId:
            if (info.is(NodeInfo::heading))
                // HeadingLevel_None is 80050, and the levels follow it.
                set_int(result, 80050 + (info.level < 1 ? 1 : info.level > 9 ? 9 : info.level));
            break;
        case UIA_IsOffscreenPropertyId: {
            UiaRect rect;
            if (SUCCEEDED(get_BoundingRectangle(&rect))) set_bool(result, rect.width <= 0 || rect.height <= 0);
            break;
        }
        }
        return S_OK;
    }

    IFACEMETHODIMP Navigate(NavigateDirection direction, IRawElementProviderFragment **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        NodeRef found;
        const HRESULT hr = ghostty_accessibility_node_navigate(state, ref, direction, &found);
        return hr == S_OK ? provider->fragment_of(found, result) : FAILED(hr) ? hr : S_OK;
    }
    IFACEMETHODIMP GetRuntimeId(SAFEARRAY **result) override {
        if (!result) return E_INVALIDARG;
        const int id[] = {UiaAppendRuntimeId, static_cast<int>(ref.instance), static_cast<int>(ref.action)};
        *result = SafeArrayCreateVector(VT_I4, 0, ARRAYSIZE(id));
        if (!*result) return E_OUTOFMEMORY;
        for (LONG i = 0; i < static_cast<LONG>(ARRAYSIZE(id)); i++) SafeArrayPutElement(*result, &i, const_cast<int *>(&id[i]));
        return S_OK;
    }
    IFACEMETHODIMP get_BoundingRectangle(UiaRect *result) override {
        if (!result) return E_INVALIDARG;
        double rect[4] = {};
        const HRESULT hr = ghostty_accessibility_node_rect(state, ref, rect);
        *result = {rect[0], rect[1], rect[2], rect[3]};
        return hr;
    }
    IFACEMETHODIMP GetEmbeddedFragmentRoots(SAFEARRAY **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        return S_OK;
    }
    IFACEMETHODIMP SetFocus() override {
        BOOL focused;
        const HRESULT hr = flag(NodeInfo::focused, &focused);
        return FAILED(hr) || focused ? hr : act("focus");
    }
    IFACEMETHODIMP get_FragmentRoot(IRawElementProviderFragmentRoot **result) override {
        return provider->get_FragmentRoot(result);
    }

    IFACEMETHODIMP ShowContextMenu() override { return act("show_context_menu"); }

    IFACEMETHODIMP Invoke() override { return act("click"); }
    IFACEMETHODIMP Toggle() override { return act("click"); }
    IFACEMETHODIMP get_ToggleState(ToggleState *result) override {
        if (!result) return E_INVALIDARG;
        NodeInfo found = {};
        const HRESULT hr = info(&found);
        *result = static_cast<ToggleState>(found.toggle_state);
        return hr;
    }

    // In a list, moving the program's focus to an item is what selects it. A
    // click would choose it. A click is what checks a radio button, and the
    // focus can be on one that isn't checked.
    IFACEMETHODIMP Select() override {
        NodeInfo found;
        const HRESULT hr = info(&found);
        return FAILED(hr) ? hr : act(found.control_type == UIA_RadioButtonControlTypeId ? "click" : "focus");
    }
    IFACEMETHODIMP AddToSelection() override { return only_if(true); }
    IFACEMETHODIMP RemoveFromSelection() override { return only_if(false); }
    IFACEMETHODIMP get_IsSelected(BOOL *result) override { return flag(NodeInfo::selected, result); }
    IFACEMETHODIMP get_SelectionContainer(IRawElementProviderSimple **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        NodeRef found;
        const HRESULT hr = ghostty_accessibility_node_container(state, ref, &found);
        if (hr != S_OK) return FAILED(hr) ? hr : S_OK;
        *result = provider->element_of(found);
        return *result ? S_OK : E_OUTOFMEMORY;
    }

    IFACEMETHODIMP GetSelection(SAFEARRAY **result) override {
        return elements(result, [this](auto add, void *context) {
            return ghostty_accessibility_node_selection(state, ref, add, context);
        });
    }
    IFACEMETHODIMP get_CanSelectMultiple(BOOL *result) override { return flag(NodeInfo::multiselectable, result); }
    IFACEMETHODIMP get_IsSelectionRequired(BOOL *result) override {
        if (!result) return E_INVALIDARG;
        *result = FALSE;
        return S_OK;
    }

    IFACEMETHODIMP Expand() override { return act("expand"); }
    IFACEMETHODIMP Collapse() override { return act("collapse"); }
    IFACEMETHODIMP get_ExpandCollapseState(ExpandCollapseState *result) override {
        if (!result) return E_INVALIDARG;
        NodeInfo found = {};
        const HRESULT hr = info(&found);
        *result = static_cast<ExpandCollapseState>(found.expand_state);
        return hr;
    }

    IFACEMETHODIMP ScrollIntoView() override { return act("scroll_into_view"); }

    IFACEMETHODIMP SetValue(LPCWSTR value) override {
        return value ? ghostty_accessibility_node_set_value(state, ref, value) : E_INVALIDARG;
    }
    IFACEMETHODIMP get_Value(BSTR *result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        return ghostty_accessibility_node_string(state, ref, NodeString::value, result);
    }
    // Whether the user can type in it, even if a client cannot set the value.
    IFACEMETHODIMP get_IsReadOnly(BOOL *result) override { return flag(NodeInfo::readonly, result); }

    // Tables and their cells. Screen readers get the headers of a cell here.
    IFACEMETHODIMP get_RowCount(int *result) override { return place(&NodePlace::rows, result); }
    IFACEMETHODIMP get_ColumnCount(int *result) override { return place(&NodePlace::cols, result); }
    // Nothing for a cell that the program has not sent, as in a long table
    // that has scrolled.
    IFACEMETHODIMP GetItem(int row, int column, IRawElementProviderSimple **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        NodePlace table;
        HRESULT hr = ghostty_accessibility_node_place(state, ref, &table);
        if (hr != S_OK) return FAILED(hr) ? hr : UIA_E_NOTSUPPORTED;
        if (row < 0 || column < 0 || row >= table.rows || column >= table.cols) return E_INVALIDARG;
        NodeRef found;
        hr = ghostty_accessibility_node_cell(state, ref, row, column, &found);
        if (hr != S_OK) return FAILED(hr) ? hr : S_OK;
        *result = provider->element_of(found);
        return *result ? S_OK : E_OUTOFMEMORY;
    }
    IFACEMETHODIMP get_RowOrColumnMajor(RowOrColumnMajor *result) override {
        if (!result) return E_INVALIDARG;
        *result = RowOrColumnMajor_RowMajor;
        return S_OK;
    }
    IFACEMETHODIMP GetRowHeaders(SAFEARRAY **result) override { return headers(Axis::row, result); }
    IFACEMETHODIMP GetColumnHeaders(SAFEARRAY **result) override { return headers(Axis::column, result); }
    IFACEMETHODIMP get_Row(int *result) override { return place(&NodePlace::row, result); }
    IFACEMETHODIMP get_Column(int *result) override { return place(&NodePlace::col, result); }
    // The protocol has no cells that span several.
    IFACEMETHODIMP get_RowSpan(int *result) override { return one(result); }
    IFACEMETHODIMP get_ColumnSpan(int *result) override { return one(result); }
    IFACEMETHODIMP get_ContainingGrid(IRawElementProviderSimple **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        NodePlace found;
        const HRESULT hr = ghostty_accessibility_node_place(state, ref, &found);
        if (hr != S_OK) return FAILED(hr) ? hr : S_OK;
        *result = provider->element_of(found.table);
        return *result ? S_OK : E_OUTOFMEMORY;
    }
    IFACEMETHODIMP GetRowHeaderItems(SAFEARRAY **result) override { return headers(Axis::row, result); }
    IFACEMETHODIMP GetColumnHeaderItems(SAFEARRAY **result) override { return headers(Axis::column, result); }

private:
    ~Node() { provider->Release(); }

    template <typename T> bool find(REFIID iid, void **result) {
        if (iid != __uuidof(T)) return false;
        *result = static_cast<T *>(this);
        return true;
    }
    HRESULT string(NodeString which, VARIANT *result) const {
        BSTR text = nullptr;
        const HRESULT hr = ghostty_accessibility_node_string(state, ref, which, &text);
        return FAILED(hr) ? hr : set_string(result, text);
    }
    // The elements that `each` calls a function with.
    template <typename Each> HRESULT elements(SAFEARRAY **result, Each each) const {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        struct Found {
            Provider *provider;
            SAFEARRAY *array;
            LONG count;
            static HRESULT add(void *context, NodeRef ref) {
                auto *self = static_cast<Found *>(context);
                SAFEARRAYBOUND bound = {static_cast<ULONG>(self->count) + 1, 0};
                HRESULT hr = SafeArrayRedim(self->array, &bound);
                if (FAILED(hr)) return hr;
                IRawElementProviderSimple *element = self->provider->element_of(ref);
                if (!element) return E_OUTOFMEMORY;
                hr = SafeArrayPutElement(self->array, &self->count, element);
                element->Release();
                self->count++;
                return hr;
            }
        } found = {provider, SafeArrayCreateVector(VT_UNKNOWN, 0, 0), 0};
        if (!found.array) return E_OUTOFMEMORY;
        const HRESULT hr = each(Found::add, &found);
        if (FAILED(hr)) SafeArrayDestroy(found.array);
        else *result = found.array;
        return hr;
    }
    HRESULT headers(Axis axis, SAFEARRAY **result) const {
        return elements(result, [this, axis](auto add, void *context) {
            return ghostty_accessibility_node_headers(state, ref, axis, add, context);
        });
    }
    // One number about where it is.
    HRESULT place(INT32 NodePlace::*which, int *result) const {
        if (!result) return E_INVALIDARG;
        NodePlace found = {};
        const HRESULT hr = ghostty_accessibility_node_place(state, ref, &found);
        *result = found.*which;
        return FAILED(hr) ? hr : S_OK;
    }
    static HRESULT one(int *result) {
        if (!result) return E_INVALIDARG;
        *result = 1;
        return S_OK;
    }
    // The protocol has no action for this, so it only works if it is so already.
    HRESULT only_if(bool selected) const {
        BOOL is;
        const HRESULT hr = flag(NodeInfo::selected, &is);
        return FAILED(hr) ? hr : !!is == selected ? S_OK : UIA_E_NOTSUPPORTED;
    }

    LONG references = 1;
};

// A pattern of a node that cannot be in Node itself, because it has functions
// with the same names as another pattern but other meanings.
template <typename Pattern, typename Base = Pattern>
class NodePattern : public Pattern {
public:
    explicit NodePattern(Node *node) : node(node) { node->AddRef(); }

    IFACEMETHODIMP QueryInterface(REFIID iid, void **result) override {
        if (!result) return E_INVALIDARG;
        if (iid != __uuidof(IUnknown) && iid != __uuidof(Pattern) && iid != __uuidof(Base)) {
            *result = nullptr;
            return E_NOINTERFACE;
        }
        *result = static_cast<Pattern *>(this);
        AddRef();
        return S_OK;
    }
    IFACEMETHODIMP_(ULONG) AddRef() override { return InterlockedIncrement(&references); }
    IFACEMETHODIMP_(ULONG) Release() override {
        const ULONG left = InterlockedDecrement(&references);
        if (left == 0) delete this;
        return left;
    }

protected:
    virtual ~NodePattern() { node->Release(); }
    Node *const node;

private:
    LONG references = 1;
};

class NodeRangeValue final : public NodePattern<IRangeValueProvider> {
public:
    using NodePattern::NodePattern;

    IFACEMETHODIMP SetValue(double value) override {
        return ghostty_accessibility_node_set_number(node->state, node->ref, value);
    }
    IFACEMETHODIMP get_Value(double *result) override { return number(&NodeInfo::num, result); }
    IFACEMETHODIMP get_IsReadOnly(BOOL *result) override { return node->flag(NodeInfo::range_readonly, result); }
    IFACEMETHODIMP get_Maximum(double *result) override { return number(&NodeInfo::max, result); }
    IFACEMETHODIMP get_Minimum(double *result) override { return number(&NodeInfo::min, result); }
    IFACEMETHODIMP get_LargeChange(double *result) override { return number(&NodeInfo::step, result); }
    IFACEMETHODIMP get_SmallChange(double *result) override { return number(&NodeInfo::step, result); }

private:
    HRESULT number(double NodeInfo::*field, double *result) const {
        if (!result) return E_INVALIDARG;
        NodeInfo found = {};
        const HRESULT hr = node->info(&found);
        *result = found.*field;
        return hr;
    }
};

// Scrolls a page at a time, which is all that the protocol has. The program does
// not say how far it is, so the percentage only tells whether there is more.
class NodeScroll final : public NodePattern<IScrollProvider> {
public:
    using NodePattern::NodePattern;

    // UIA_ScrollPatternNoScroll, which not every SDK has.
    static constexpr double no_scroll = -1;

    IFACEMETHODIMP Scroll(ScrollAmount across, ScrollAmount down) override {
        if (across != ScrollAmount_NoAmount) return UIA_E_INVALIDOPERATION;
        switch (down) {
        case ScrollAmount_NoAmount: return S_OK;
        case ScrollAmount_LargeDecrement:
        case ScrollAmount_SmallDecrement: return node->act("scroll_up");
        case ScrollAmount_LargeIncrement:
        case ScrollAmount_SmallIncrement: return node->act("scroll_down");
        }
        return E_INVALIDARG;
    }
    IFACEMETHODIMP SetScrollPercent(double across, double down) override {
        return across == no_scroll && down == no_scroll ? S_OK : UIA_E_INVALIDOPERATION;
    }
    IFACEMETHODIMP get_HorizontalScrollPercent(double *result) override { return number(no_scroll, result); }
    IFACEMETHODIMP get_VerticalScrollPercent(double *result) override {
        if (!result) return E_INVALIDARG;
        NodeInfo info;
        const HRESULT hr = node->info(&info);
        *result = FAILED(hr) ? no_scroll : !info.is(NodeInfo::scroll_up) ? 0 : info.is(NodeInfo::scroll_down) ? 50 : 100;
        return hr;
    }
    IFACEMETHODIMP get_HorizontalViewSize(double *result) override { return number(100, result); }
    IFACEMETHODIMP get_VerticalViewSize(double *result) override { return number(50, result); }
    IFACEMETHODIMP get_HorizontallyScrollable(BOOL *result) override {
        if (!result) return E_INVALIDARG;
        *result = FALSE;
        return S_OK;
    }
    IFACEMETHODIMP get_VerticallyScrollable(BOOL *result) override {
        if (!result) return E_INVALIDARG;
        *result = TRUE;
        return S_OK;
    }

private:
    static HRESULT number(double value, double *result) {
        if (!result) return E_INVALIDARG;
        *result = value;
        return S_OK;
    }
};

// Windows closes things with this pattern, and it is the only way to ask for it.
class NodeWindow final : public NodePattern<IWindowProvider> {
public:
    using NodePattern::NodePattern;

    IFACEMETHODIMP Close() override { return node->act("dismiss"); }
    IFACEMETHODIMP SetVisualState(WindowVisualState) override { return UIA_E_INVALIDOPERATION; }
    IFACEMETHODIMP WaitForInputIdle(int, BOOL *result) override { return is(TRUE, result); }
    IFACEMETHODIMP get_CanMaximize(BOOL *result) override { return is(FALSE, result); }
    IFACEMETHODIMP get_CanMinimize(BOOL *result) override { return is(FALSE, result); }
    IFACEMETHODIMP get_IsModal(BOOL *result) override { return node->flag(NodeInfo::dialog, result); }
    IFACEMETHODIMP get_IsTopmost(BOOL *result) override { return is(FALSE, result); }
    IFACEMETHODIMP get_WindowVisualState(WindowVisualState *result) override { return is(WindowVisualState_Normal, result); }
    IFACEMETHODIMP get_WindowInteractionState(WindowInteractionState *result) override {
        return is(WindowInteractionState_ReadyForUserInteraction, result);
    }

private:
    template <typename T>
    static HRESULT is(T value, T *result) {
        if (!result) return E_INVALIDARG;
        *result = value;
        return S_OK;
    }
};

class NodeText final : public NodePattern<ITextProvider2, ITextProvider> {
public:
    using NodePattern::NodePattern;

    IFACEMETHODIMP GetSelection(SAFEARRAY **result) override {
        return node->provider->array_of(RangeKind::selection, node->ref, result);
    }
    // The program does not say which part it shows.
    IFACEMETHODIMP GetVisibleRanges(SAFEARRAY **result) override {
        return node->provider->array_of(RangeKind::document, node->ref, result);
    }
    IFACEMETHODIMP RangeFromChild(IRawElementProviderSimple *, ITextRangeProvider **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        return E_INVALIDARG;
    }
    IFACEMETHODIMP RangeFromPoint(UiaPoint point, ITextRangeProvider **result) override {
        return node->provider->range_at(point, node->ref, result);
    }
    IFACEMETHODIMP get_DocumentRange(ITextRangeProvider **result) override {
        return node->provider->range_of(RangeKind::document, node->ref, result);
    }
    IFACEMETHODIMP get_SupportedTextSelection(SupportedTextSelection *result) override {
        return node->provider->get_SupportedTextSelection(result);
    }
    IFACEMETHODIMP RangeFromAnnotation(IRawElementProviderSimple *, ITextRangeProvider **result) override {
        if (!result) return E_INVALIDARG;
        *result = nullptr;
        return E_INVALIDARG;
    }
    IFACEMETHODIMP GetCaretRange(BOOL *active, ITextRangeProvider **result) override {
        const HRESULT hr = node->flag(NodeInfo::focused, active);
        return FAILED(hr) ? hr : node->provider->range_of(RangeKind::caret, node->ref, result);
    }
};

HRESULT Node::GetPatternProvider(PATTERNID id, IUnknown **result) {
    if (!result) return E_INVALIDARG;
    *result = nullptr;
    NodeInfo info;
    const HRESULT hr = this->info(&info);
    if (FAILED(hr)) return hr;
    const auto offer = [&](NodeInfo::Flag flag, IUnknown *pattern) {
        if (!info.is(flag)) return;
        pattern->AddRef();
        *result = pattern;
    };
    switch (id) {
    case UIA_InvokePatternId: offer(NodeInfo::invoke, static_cast<IInvokeProvider *>(this)); break;
    case UIA_TogglePatternId: offer(NodeInfo::toggle, static_cast<IToggleProvider *>(this)); break;
    case UIA_SelectionItemPatternId: offer(NodeInfo::selection_item, static_cast<ISelectionItemProvider *>(this)); break;
    case UIA_SelectionPatternId: offer(NodeInfo::selection, static_cast<ISelectionProvider *>(this)); break;
    case UIA_ExpandCollapsePatternId: offer(NodeInfo::expandable, static_cast<IExpandCollapseProvider *>(this)); break;
    case UIA_ScrollItemPatternId: offer(NodeInfo::scroll_item, static_cast<IScrollItemProvider *>(this)); break;
    case UIA_ValuePatternId: offer(NodeInfo::value, static_cast<IValueProvider *>(this)); break;
    case UIA_RangeValuePatternId:
        if (!info.is(NodeInfo::range_value)) break;
        *result = new (std::nothrow) NodeRangeValue(this);
        return *result ? S_OK : E_OUTOFMEMORY;
    case UIA_ScrollPatternId:
        if (!info.is(NodeInfo::scroll_up) && !info.is(NodeInfo::scroll_down)) break;
        *result = new (std::nothrow) NodeScroll(this);
        return *result ? S_OK : E_OUTOFMEMORY;
    case UIA_WindowPatternId:
        if (!info.is(NodeInfo::dismissable)) break;
        *result = new (std::nothrow) NodeWindow(this);
        return *result ? S_OK : E_OUTOFMEMORY;
    case UIA_TextPatternId:
    case UIA_TextPattern2Id:
        if (!info.is(NodeInfo::text)) break;
        *result = new (std::nothrow) NodeText(this);
        return *result ? S_OK : E_OUTOFMEMORY;
    case UIA_GridPatternId:
    case UIA_TablePatternId:
    case UIA_GridItemPatternId:
    case UIA_TableItemPatternId: {
        NodePlace place;
        const HRESULT placed = ghostty_accessibility_node_place(state, ref, &place);
        if (placed != S_OK) return FAILED(placed) ? placed : S_OK;
        const bool of_table = id == UIA_GridPatternId || id == UIA_TablePatternId;
        // Only tables with headers have the Table pattern.
        if (of_table != !!place.is_table || (id == UIA_TablePatternId && !place.has_headers)) break;
        *result = id == UIA_GridPatternId ? static_cast<IUnknown *>(static_cast<IGridProvider *>(this))
            : id == UIA_TablePatternId ? static_cast<IUnknown *>(static_cast<ITableProvider *>(this))
            : id == UIA_GridItemPatternId ? static_cast<IUnknown *>(static_cast<IGridItemProvider *>(this))
            : static_cast<IUnknown *>(static_cast<ITableItemProvider *>(this));
        AddRef();
        break;
    }
    }
    return S_OK;
}

IRawElementProviderSimple *Provider::element_of(NodeRef ref) {
    if (!ref.is_pane()) return new (std::nothrow) Node(this, ref);
    AddRef();
    return this;
}

HRESULT Provider::fragment_of(NodeRef ref, IRawElementProviderFragment **result) {
    if (ref.is_pane()) {
        AddRef();
        *result = this;
        return S_OK;
    }
    *result = new (std::nothrow) Node(this, ref);
    return *result ? S_OK : E_OUTOFMEMORY;
}

// For an event about a node or the pane.
struct Element {
    IRawElementProviderSimple *const provider;
    Element(Provider *pane, NodeRef ref) : provider(pane->element_of(ref)) {}
    ~Element() { if (provider) provider->Release(); }
};

} // namespace

// On failure the caller keeps `state`; otherwise the last reference to the
// provider destroys it.
extern "C" Provider *ghostty_accessibility_provider_create(void *state, HWND hwnd) {
    if (!load_api()) return nullptr;
    auto *provider = new (std::nothrow) Provider(state, hwnd);
    if (provider && !provider->init()) {
        operator delete(provider);
        return nullptr;
    }
    return provider;
}

extern "C" void ghostty_accessibility_provider_release(Provider *provider) { provider->Release(); }

extern "C" LRESULT ghostty_accessibility_provider_return(Provider *provider, HWND hwnd, WPARAM wparam, LPARAM lparam) {
    return api.return_provider(hwnd, wparam, lparam, provider);
}

// A window that returned a provider is being destroyed.
extern "C" void ghostty_accessibility_window_destroyed(HWND hwnd) {
    if (api.return_provider) api.return_provider(hwnd, 0, 0, nullptr);
}

extern "C" void ghostty_accessibility_provider_schedule_check(Provider *provider, DWORD delay_ms) {
    provider->schedule_check(delay_ms);
}

extern "C" void ghostty_accessibility_provider_focus_changed(Provider *provider) {
    provider->submit(Provider::focus_changed);
}

extern "C" void ghostty_accessibility_provider_disconnect(Provider *provider) {
    provider->submit(Provider::disconnect);
}

extern "C" BOOL ghostty_accessibility_clients_listening() {
    return api.clients_listening && api.clients_listening();
}

// Called from ghostty_accessibility_check, with no lock held: a client that
// handles an event can call the provider before the call returns.
extern "C" void ghostty_accessibility_provider_raise(Provider *provider, BOOL text, BOOL caret, BSTR output) {
    if (text) api.raise_event(provider, UIA_Text_TextChangedEventId);
    if (caret) api.raise_event(provider, UIA_Text_TextSelectionChangedEventId);
    if (!output || !api.raise_notification) return;
    // The kind, processing and activity ID that Windows Terminal uses, so
    // that screen reader settings for terminal output apply.
    BSTR activity = SysAllocString(L"TerminalTextOutput");
    if (activity) api.raise_notification(provider, NotificationKind_ActionCompleted,
                                         NotificationProcessing_All, output, activity);
    SysFreeString(activity);
}

extern "C" void ghostty_accessibility_provider_schedule_tree(Provider *provider, DWORD delay_ms) {
    provider->schedule_tree(delay_ms);
}

// These are called from ghostty_accessibility_tree, with no lock held that a
// client could need.
extern "C" void ghostty_accessibility_raise_structure_changed(Provider *provider) {
    api.raise_structure(provider, StructureChangeType_ChildrenInvalidated, nullptr, 0);
}

extern "C" void ghostty_accessibility_node_raise(Provider *pane, NodeRef ref, EVENTID event) {
    const Element element(pane, ref);
    if (element.provider) api.raise_event(element.provider, event);
}

// The caller keeps the strings.
extern "C" void ghostty_accessibility_node_raise_string(Provider *pane, NodeRef ref, PROPERTYID property, BSTR old, BSTR now) {
    if (property == UIA_ItemStatusPropertyId && !is_english()) return;
    const Element element(pane, ref);
    VARIANT a = {}, b = {};
    set_string(&a, old);
    set_string(&b, now);
    if (element.provider) api.raise_property(element.provider, property, a, b);
}

extern "C" void ghostty_accessibility_node_raise_integer(Provider *pane, NodeRef ref, PROPERTYID property, int old, int now, BOOL boolean) {
    const Element element(pane, ref);
    VARIANT a = {}, b = {};
    if (boolean) {
        set_bool(&a, old);
        set_bool(&b, now);
    } else {
        set_int(&a, old);
        set_int(&b, now);
    }
    if (element.provider) api.raise_property(element.provider, property, a, b);
}

extern "C" void ghostty_accessibility_node_raise_number(Provider *pane, NodeRef ref, PROPERTYID property, double old, double now) {
    const Element element(pane, ref);
    VARIANT a = {}, b = {};
    a.vt = b.vt = VT_R8;
    a.dblVal = old;
    b.dblVal = now;
    if (element.provider) api.raise_property(element.provider, property, a, b);
}

extern "C" void ghostty_accessibility_node_notify(Provider *pane, NodeRef ref, NotificationProcessing processing, BSTR text) {
    if (!api.raise_notification) return;
    const Element element(pane, ref);
    BSTR activity = SysAllocString(L"SemanticTreeAnnouncement");
    if (element.provider && activity)
        api.raise_notification(element.provider, NotificationKind_Other, processing, text, activity);
    SysFreeString(activity);
}
