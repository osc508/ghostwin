param([Parameter(Mandatory=$true)][string]$ExePath)

# A screen reader's view of a program that describes its interface as a tree
# (OSC 508). A small program in a test-owned window sends one. This process
# is a UI Automation client, which reads the elements, follows the focus and
# uses their patterns. All input goes to the window as messages; no global
# input is used.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'support.ps1')
. (Join-Path $PSScriptRoot 'owned_windows.ps1')
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, WindowsBase

function Wait-For($condition, $description) {
    $deadline = (Get-Date).AddSeconds(20)
    while ($true) {
        # An element can go away while it is read.
        $result = try { & $condition } catch [System.Windows.Automation.ElementNotAvailableException] { $false }
        if ($result) { break }
        $proc.Refresh()
        if ($proc.HasExited) { throw "Test process exited: $description" }
        if ((Get-Date) -gt $deadline) { throw "Timed out: $description. Diagnostics: $taskDir" }
        Start-Sleep -Milliseconds 50
    }
}
function Assert-Equal($actual, $expected, $description) {
    if ($actual -cne $expected) { throw "${description}: got [$actual], expected [$expected]" }
    Write-Output "PASS=$description"
}
function Assert-True($condition, $description) {
    if (-not $condition) { throw $description }
    Write-Output "PASS=$description"
}
function Send-Text([string]$text) {
    foreach ($char in $text.ToCharArray()) { [OwnedTestWindows]::Post($pane, 0x102, [int]$char, 1) }
}
# The managed client knows nothing about landmarks. The first methods of each interface are only there for their place.
Add-Type @"
using System; using System.Runtime.InteropServices;
[ComImport, Guid("352ffba8-0973-437c-a61f-f64cafd81df9"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)] public interface IUiaCondition { }
[ComImport, Guid("d22108aa-8ac5-49a5-837b-37bbb3d7591e"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)] public interface IUiaElement {
    void _1(); void _2();
    IUiaElement FindFirst(int scope, IUiaCondition condition);
    void _4(); void _5(); void _6(); void _7();
    [return: MarshalAs(UnmanagedType.Struct)] object GetCurrentPropertyValue(int id);
}
[ComImport, Guid("30cbe57d-d9d0-452a-ab13-7ac5ac4825ee"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)] public interface IUia {
    void _1(); void _2(); void _3();
    IUiaElement ElementFromHandle(IntPtr window);
    void _5(); void _6(); void _7(); void _8(); void _9(); void _10(); void _11(); void _12(); void _13(); void _14(); void _15(); void _16(); void _17(); void _18(); void _19(); void _20();
    IUiaCondition CreatePropertyCondition(int id, [MarshalAs(UnmanagedType.Struct)] object value);
}
[ComImport, Guid("14314595-b4bc-4055-95f2-58f2e42c9855"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)] public interface IUiaElements {
    int Length { get; }
    IUiaElement GetElement(int index);
}
public static class Uia {
    static readonly IUia client = (IUia)Activator.CreateInstance(Type.GetTypeFromCLSID(new Guid("ff48dba4-60ef-4201-aa87-54103eef594e")));
    public static object Property(IntPtr window, int id, int property) {
        return client.ElementFromHandle(window).FindFirst(4, client.CreatePropertyCondition(30011, "osc508-" + id)).GetCurrentPropertyValue(property);
    }
    // The ids of the elements that a property refers to.
    public static string Related(IntPtr window, int id, int property) {
        var found = Property(window, id, property) as IUiaElements;
        var ids = new System.Collections.Generic.List<string>();
        for (int i = 0; found != null && i < found.Length; i++) ids.Add((string)found.GetElement(i).GetCurrentPropertyValue(30011));
        return string.Join(" ", ids);
    }
}
"@
$automation = [System.Windows.Automation.AutomationElement]
$walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
function Element-Of([int]$id) {
    $condition = New-Object System.Windows.Automation.PropertyCondition($automation::AutomationIdProperty, "osc508-$id")
    $automation::FromHandle($pane).FindFirst('Descendants', $condition)
}
# The usual search passes over what is left out of the view that screen readers use.
function Element-Left-Out([int]$id) {
    $request = New-Object System.Windows.Automation.CacheRequest
    $request.TreeFilter = [System.Windows.Automation.Automation]::RawViewCondition
    $active = $request.Activate()
    try { $element = Element-Of $id } finally { $active.Dispose() }
    if (-not $element) { throw "element $id is not there at all" }
    $element
}
function Pattern-Of($element, [string]$name) {
    $pattern = $null
    [void]$element.TryGetCurrentPattern(([Type]"System.Windows.Automation.${name}Pattern")::Pattern, [ref]$pattern)
    $pattern
}
# Not the pattern itself, since a function returns an empty one as nothing.
function Has-Pattern($element, [string]$name) { $null -ne (Pattern-Of $element $name) }
# What the program was asked to do.
function Asked {
    if (-not (Test-Path $log)) { return '' }
    # The program can be writing to it.
    $reader = [IO.StreamReader][IO.File]::Open($log, 'Open', 'Read', 'ReadWrite')
    try { $reader.ReadToEnd() } finally { $reader.Dispose() }
}

$program = @'
param([string]$log)
Add-Type @"
using System; using System.Runtime.InteropServices;
public static class Con {
    [DllImport("kernel32")] static extern IntPtr GetStdHandle(int n);
    [DllImport("kernel32")] static extern bool SetConsoleMode(IntPtr h, uint mode);
    public static void Raw() { SetConsoleMode(GetStdHandle(-10), 0x200); SetConsoleMode(GetStdHandle(-11), 0xF); }
}
"@
[Con]::Raw()
$in = [Console]::OpenStandardInput(); $out = [Console]::OpenStandardOutput()
function Send([string]$s) { $b = [Text.Encoding]::UTF8.GetBytes($s); $out.Write($b, 0, $b.Length); $out.Flush() }
function Message([string]$head, $data) {
    $json = ConvertTo-Json $data -Compress -Depth 9
    $code = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json)).TrimEnd('='); $parts = [Math]::Ceiling($code.Length / 3900)
    # A sequence has at most 4096 bytes, so a longer message goes in parts.
    for ($n = 0; $n -lt $parts; $n++) {
        $part = $code.Substring($n * 3900, [Math]::Min(3900, $code.Length - $n * 3900))
        $more = if ($parts -gt 1) { ":i=1:n=${n}:m=$([int]($n -lt $parts - 1))" } else { '' }
        Send ("$e]508;$head${more}:k=$script:key;$part" + [char]27 + '\')
    }
}
$e = [string][char]27; $fruit = 'alpha', 'beta', 'gamma'; $script:at = 0; $script:theme = 61; $script:seq = 0; $script:name = 'gr' + [char]0xFC + 'n'
function Tree {
    $script:seq = 1
    $nodes = @(
        @{ id = 1; role = 'group'; label = 'Picker'; children = 2, 3, 4, 9, 20, 5, 6, 7, 8, 80, 84, 90, 92, 94, 95, 96, 97, 98, 99, 100, 101, 102, 104, 105 },
        @{ id = 2; role = 'textbox'; label = 'Name'; description = 'Any name'; value = $script:name; sel = @{ anchor = 1; focus = 3 }; actions = @('set_value', 'set_selection'); controls = @(3); bounds = 0, 0, 20, 1 },
        @{ id = 3; role = 'listbox'; label = 'Fruit'; busy = $true; lang = 'fr'; children = 10, 11, 12; bounds = 0, 1, 20, 3 },
        @{ id = 4; role = 'slider'; label = 'Size'; num = 5; min = 0; max = 10; actions = @('increment', 'decrement'); bounds = 0, 4, 20, 1 },
        @{ id = 9; role = 'spinbutton'; label = 'Hours'; num = 7; min = 0; max = 23; actions = @('increment', 'decrement') },
        @{ id = 5; role = 'switch'; label = 'Line numbers'; checked = $true; actions = @('click') },
        @{ id = 6; role = 'switch'; label = 'Word wrap'; checked = $false; actions = @('click') },
        @{ id = 7; role = 'button'; label = 'Bold'; pressed = $true; actions = @('click') },
        @{ id = 8; role = 'radiogroup'; label = 'Theme'; children = 60, 61 },
        @{ id = 80; role = 'paragraph'; children = 81, 82, 83 },
        @{ id = 81; role = 'text'; label = 'You can' }, @{ id = 82; role = 'link'; label = 'work offline'; actions = @('click') }, @{ id = 83; role = 'text'; label = 'in between.' },
        @{ id = 84; role = 'paragraph'; label = 'Both versions stay.'; children = @(85) }, @{ id = 85; role = 'link'; label = 'both versions'; actions = @('click') },
        @{ id = 90; role = 'region'; label = 'Builds'; children = @(91) }, @{ id = 91; role = 'button'; label = 'Retry'; actions = @('click') },
        @{ id = 92; role = 'region'; children = @(93) }, @{ id = 93; role = 'button'; label = 'Loose'; actions = @('click') },
        @{ id = 94; role = 'alert'; value = 'Disk almost full' }, @{ id = 95; role = 'log'; label = 'Output'; value = 'one' }, @{ id = 96; role = 'timer'; value = '1:00' },
        @{ id = 97; role = 'note'; label = 'Tip' }, @{ id = 98; role = 'figure'; label = 'Chart' }, @{ id = 99; role = 'code'; value = 'make test' },
        @{ id = 100; role = 'button'; label = 'Sort'; expanded = $false; has_popup = 'menu' }, @{ id = 101; role = 'button'; label = 'Rename'; has_popup = 'dialog' },
        @{ id = 104; role = 'slider'; label = 'Volume'; num = 5; min = 0; max = 10; orientation = 'vertical' }, @{ id = 105; role = 'tablist'; label = 'Views'; orientation = 'vertical'; children = @(106) },
        @{ id = 106; role = 'tab'; label = 'Code'; selected = $true; actions = @('click') },
        @{ id = 102; role = 'dialog'; label = 'Help'; children = @(103); actions = @('dismiss') },
        @{ id = 103; role = 'document'; label = 'Keys'; value = 'j is down'; actions = @('scroll_down'); custom_actions = @(@{ id = 7; label = 'Copy' }, @{ id = 9; label = 'Print' }) },
        @{ id = 60; role = 'radio'; label = 'Light'; checked = ($script:theme -eq 60); actions = @('click') },
        @{ id = 61; role = 'radio'; label = 'Dark'; checked = ($script:theme -eq 61); actions = @('click') },
        @{ id = 20; role = 'grid'; label = 'People'; rows = 9; children = 30, 40, 50 },
        @{ id = 30; role = 'row'; children = 31, 32 }, @{ id = 31; role = 'columnheader'; label = 'Name' }, @{ id = 32; role = 'columnheader'; label = 'City' },
        @{ id = 40; role = 'row'; children = 41, 42 }, @{ id = 41; role = 'rowheader'; label = 'Ada Berg' }, @{ id = 42; role = 'gridcell'; label = 'Oslo' },
        @{ id = 50; role = 'row'; row = 7; label = 'Bo Dahl, Lund'; children = 51, 52 }, @{ id = 51; role = 'rowheader'; label = 'Bo Dahl' }, @{ id = 52; role = 'gridcell'; label = 'Lund' })
    for ($i = 0; $i -lt 3; $i++) {
        $nodes += @{ id = 10 + $i; role = 'option'; label = $fruit[$i]; pos = $i + 1; size = 3; selected = ($i -eq $script:at); actions = @('click', 'focus'); bounds = 0, ($i + 1), 20, 1 }
    }
    Message 't=update:f=1' @{ seq = 1; full = $true; root = 1; focus = 10 + $script:at; name = 'picker'; nodes = $nodes }
}
Send "$e[?1049h$e[HName: green$e[2;1Halpha$e[3;1Hbeta$e[4;1Hgamma$e[5;1HSize$e[?2508h"
$pending = ''; $buffer = New-Object byte[] 4096
while (($n = $in.Read($buffer, 0, 4096)) -gt 0) {
    $pending += [Text.Encoding]::UTF8.GetString($buffer, 0, $n)
    while ($pending -match "^(?s)(?:$e\[\?508;([\d;]*)y|$e\]508;(.*?)$e\\|([^$e]))") {
        $pending = $pending.Substring($matches[0].Length)
        if ($matches[1]) {
            $p = $matches[1].Split(';')
            if ($p[0] -eq '1') { $script:key = $p[6..8] -join '.'; if ([int]$p[5] -band 1) { Send "$e[?2509h" }; if ([int]$p[5] -band 2) { Send "$e[?2510h" } }
            if ($p[0] -eq '2') { Tree }
            if ($p[0] -eq '4') {
                [IO.File]::AppendAllText($log, "action $($p[2..($p.Length - 1)] -join ' ')`n")
                if ([int]$p[2] -in 60, 61) { $script:theme = [int]$p[2]; Tree }
                elseif ([int]$p[2] -in 10, 11, 12) { $script:at = [int]$p[2] - 10; Tree }
            }
        } elseif ($matches[2]) {
            $parts = $matches[2].Split(';'); $data = $parts[1]; while ($data.Length % 4) { $data += '=' }
            [IO.File]::AppendAllText($log, "$($parts[0]) $([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($data)))`n")
        } elseif ($matches[3] -eq 'j') { $script:at = ($script:at + 1) % 3; Tree }
        elseif ($matches[3] -eq 'q') { Send "$e[?2508l$e[?1049lbye"; Start-Sleep 60; exit }
    }
}
'@

Exit-IfSessionLocked 'The semantic tree test'
$taskDir = Join-Path $env:TEMP ('ghostty-semantic-tree-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $taskDir | Out-Null
$script = Join-Path $taskDir 'program.ps1'
$log = Join-Path $taskDir 'asked.txt'
[IO.File]::WriteAllText($script, $program)
$arguments = '--config-default-files=false --auto-update=off --shell-integration=none --confirm-close-surface=false' +
    ' --window-width=60 --window-height=16' +
    " --command=`"powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script $log`""
$proc = $null
$passed = $false
try {
    $proc = Start-Process -FilePath $ExePath -ArgumentList $arguments -PassThru
    $procHandle = $proc.Handle
    [OwnedTestWindows]::Pid = $proc.Id
    Wait-For { @([OwnedTestWindows]::Find('GhosttyWindow', [IntPtr]::Zero)).Count -eq 1 } 'window'
    $window = [OwnedTestWindows]::Find('GhosttyWindow', [IntPtr]::Zero)[0]
    Wait-For { @([OwnedTestWindows]::Find('GhosttyTerminal', $window)).Count -eq 1 } 'terminal pane'
    $pane = [OwnedTestWindows]::Find('GhosttyTerminal', $window)[0]

    # The first request of a client makes the terminal ask for the tree.
    Wait-For { $null -ne (Element-Of 11) } "the program's tree"
    $root = $walker.GetFirstChild($automation::FromHandle($pane))
    Assert-Equal $root.Current.Name 'picker, Picker' 'the tree is under the pane, with the name of the program'
    $names = @(); $child = $walker.GetFirstChild($root)
    while ($child) { $names += $child.Current.ControlType.ProgrammaticName + ' ' + $child.Current.Name; $child = $walker.GetNextSibling($child) }
    Assert-Equal ($names -join ', ') 'ControlType.Edit Name, ControlType.List Fruit, ControlType.Slider Size, ControlType.Spinner Hours, ControlType.DataGrid People, ControlType.Button Line numbers, ControlType.Button Word wrap, ControlType.Button Bold, ControlType.Group Theme, ControlType.Text You can, ControlType.Hyperlink work offline, ControlType.Text in between., ControlType.Text Both versions stay., ControlType.Group Builds, ControlType.Button Loose, ControlType.Group , ControlType.Group Output, ControlType.Group , ControlType.Group Tip, ControlType.Group Chart, ControlType.Text make test, ControlType.Button Sort, ControlType.Button Rename, ControlType.Pane Help' 'its elements are in order'
    Assert-True ($walker.GetParent((Element-Of 12)) -eq (Element-Of 3)) 'an option is in its list'
    Assert-True (-not (Has-Pattern ($automation::FromHandle($pane)) 'Text')) 'the text of the screen is out of the way'

    # Focus. It moves with the program, and a client can move it.
    $alpha = Element-Of 10
    Assert-True ((Pattern-Of $alpha 'SelectionItem').Current.IsSelected) 'the first option is selected'
    Assert-Equal @((Pattern-Of (Element-Of 3) 'Selection').Current.GetSelection())[0].Current.Name 'alpha' 'the list says which'
    Send-Text 'j'
    Wait-For { (Pattern-Of (Element-Of 11) 'SelectionItem').Current.IsSelected } 'the second option is selected'
    Assert-True (-not (Pattern-Of $alpha 'SelectionItem').Current.IsSelected) 'an element that a client holds stays current'
    (Pattern-Of (Element-Of 12) 'Invoke').Invoke()
    Wait-For { (Asked) -match 'action 12 1\n' } 'invoking an element clicks it in the program'
    Wait-For { (Pattern-Of (Element-Of 12) 'SelectionItem').Current.IsSelected } 'and the tree follows'
    (Pattern-Of $alpha 'SelectionItem').Select()
    Wait-For { (Asked) -match 'action 10 2\n' } 'selecting an option focuses it in the program'
    Write-Output 'PASS=clients can use the elements'

    # A text field.
    $field = Element-Of 2
    $name = 'gr' + [char]0xFC + 'n'
    Assert-Equal $field.Current.HelpText 'Any name' 'a field has its description'
    Assert-Equal (Pattern-Of $field 'Value').Current.Value $name 'and its value'
    $text = Pattern-Of $field 'Text'
    Assert-Equal $text.DocumentRange.GetText(-1) $name 'and its text'
    Assert-Equal $text.GetSelection()[0].GetText(-1) ('r' + [char]0xFC) 'and its selection'
    Assert-True ($text.DocumentRange.GetEnclosingElement() -eq $field) 'the text belongs to the field'
    $range = $text.DocumentRange
    [void]$range.MoveEndpointByUnit('End', 'Character', -3)
    $range.Select()
    Wait-For { (Asked) -match 'node=2:do=set_selection.*"focus":1' } 'a client can select text'
    (Pattern-Of $field 'Value').SetValue('blue')
    Wait-For { (Asked) -match 'node=2:do=set_value.*blue' } 'a client can set a value'
    (Pattern-Of $field 'Value').SetValue('r' + [char]27 + '[Aed')
    Wait-For { (Asked) -match 'node=2:do=set_value.*"r\[Aed"' } 'but no control characters'
    Write-Output 'PASS=clients can edit a field'

    $slider = Pattern-Of (Element-Of 4) 'RangeValue'
    Assert-Equal "$($slider.Current.Value) of $($slider.Current.Maximum)" '5 of 10' 'a slider has a number'
    $slider.SetValue(6)
    Wait-For { (Asked) -match 'action 4 5\n' } 'a client can move a slider by a step'

    Assert-True (-not (Has-Pattern (Element-Of 4) 'Value')) 'and only a number'

    # JAWS needs a spin button's number as text too.
    $hours = Element-Of 9
    Assert-Equal (Pattern-Of $hours 'RangeValue').Current.Value 7.0 'a spin button has a number'
    Assert-Equal (Pattern-Of $hours 'Value').Current.Value '7' 'and the same as text'
    Assert-True (-not (Pattern-Of $hours 'Value').Current.IsReadOnly) 'which can be changed'
    (Pattern-Of $hours 'Value').SetValue('9')
    Wait-For { (Asked) -match 'action 9 5\n' } 'a client can move a spin button by a step with text'
    $refused = $false
    try { (Pattern-Of $hours 'Value').SetValue('noon') } catch { $refused = $true }
    Assert-True $refused 'but not with text that is not a number'

    # Buttons that can be toggled. Only a switch says what it is, and only in English.
    function Toggle-Of([int]$id) { $e = Element-Of $id; "$($e.Current.LocalizedControlType), $((Pattern-Of $e 'Toggle').Current.ToggleState)" }
    $button = (Element-Of 7).Current.LocalizedControlType
    $switch = if ((Get-UICulture).TwoLetterISOLanguageName -eq 'en') { 'toggle switch' } else { $button }
    Assert-Equal (Toggle-Of 5) "$switch, On" 'a switch that is on says that it is a switch'
    Assert-Equal (Toggle-Of 6) "$switch, Off" 'and so does one that is off'
    Assert-Equal (Toggle-Of 7) "$button, On" 'a toggle button does not'
    Assert-True ($button -cne 'toggle switch') 'and has the usual word'

    # Radio buttons. They are selected, not toggled, and their group says which one is.
    $light = Element-Of 60
    Assert-Equal $light.Current.ControlType.ProgrammaticName 'ControlType.RadioButton' 'a radio button is one'
    Assert-True (-not (Has-Pattern $light 'Toggle') -and -not (Has-Pattern $light 'Invoke')) 'and cannot be toggled'
    Assert-True (-not (Pattern-Of $light 'SelectionItem').Current.IsSelected) 'one that is not checked is not selected'
    Assert-True (Pattern-Of (Element-Of 61) 'SelectionItem').Current.IsSelected 'one that is checked is'
    Assert-Equal (Pattern-Of $light 'SelectionItem').Current.SelectionContainer.Current.Name 'Theme' 'it belongs to its group'
    Assert-Equal @((Pattern-Of (Element-Of 8) 'Selection').Current.GetSelection())[0].Current.Name 'Dark' 'which says what is selected'
    (Pattern-Of $light 'SelectionItem').Select()
    Wait-For { (Asked) -match 'action 60 1\n' } 'selecting a radio button clicks it in the program'
    Wait-For { (Pattern-Of $light 'SelectionItem').Current.IsSelected } 'and then it is selected'

    # A table. A cell says where it is and which headers it has.
    function Names($elements) { @($elements | ForEach-Object { $_.Current.Name }) -join ', ' }
    $people = Element-Of 20; $grid = Pattern-Of $people 'Grid'; $table = Pattern-Of $people 'Table'
    Assert-Equal "$($grid.Current.RowCount) x $($grid.Current.ColumnCount)" '9 x 2' 'a grid has its size'
    Assert-Equal $grid.GetItem(7, 1).Current.Name 'Lund' 'and its cells'
    Assert-True ($null -eq $grid.GetItem(5, 1)) 'and nothing for one that was not sent'
    Assert-Equal (Names $table.Current.GetColumnHeaders()) 'Name, City' 'a table has its column headers'
    Assert-Equal (Names $table.Current.GetRowHeaders()) 'Ada Berg, Bo Dahl' 'and its row headers'
    $cell = (Pattern-Of (Element-Of 42) 'TableItem').Current
    Assert-Equal "$($cell.Row), $($cell.Column)" '1, 1' 'a cell has a place'
    Assert-Equal (Names $cell.GetColumnHeaderItems()) 'City' 'and a column header'
    Assert-Equal (Names $cell.GetRowHeaderItems()) 'Ada Berg' 'and a row header'
    Assert-True ($cell.ContainingGrid -eq $people) 'and a grid'
    $header = (Pattern-Of (Element-Of 51) 'TableItem').Current
    Assert-Equal (Names $header.GetColumnHeaderItems()) 'Name' 'a row header has a column header'
    Assert-Equal (Names $header.GetRowHeaderItems()) '' 'and is not its own'
    Assert-True (-not (Has-Pattern (Element-Of 50) 'GridItem')) 'a row is not a cell'
    Assert-True (-not (Element-Left-Out 40).Current.IsControlElement) 'a row without a name is left out'
    Assert-True (Element-Of 50).Current.IsControlElement 'a row with one is not'

    # Narrator skips text that is inside other text, so a paragraph with a link in it is a group.
    $paragraph = Element-Left-Out 80
    Assert-Equal $paragraph.Current.ControlType.ProgrammaticName 'ControlType.Group' 'a paragraph that only holds others is a group'
    Assert-True (-not $paragraph.Current.IsControlElement -and -not $paragraph.Current.IsContentElement) 'and is left out'
    Assert-Equal $walker.GetParent((Element-Of 85)).Current.Name 'Both versions stay.' 'one with a label is not'

    # Roles that UI Automation has no control type for. Only a word says what they are, and only in English.
    $english = (Get-UICulture).TwoLetterISOLanguageName -eq 'en'
    $group = (Element-Of 1).Current.LocalizedControlType; $plain = (Element-Of 81).Current.LocalizedControlType
    # The word, how live it is, and which landmark: 80000 is one with a word of its own.
    function Kind-Of([int]$id) { "$((Element-Of $id).Current.LocalizedControlType), $([Uia]::Property($pane, $id, 30135)), $([Uia]::Property($pane, $id, 30157)) $([Uia]::Property($pane, $id, 30158))" }
    foreach ($case in @(90, 'region', 0, '80000 region'), @(94, 'alert', 2, '0 '), @(95, 'log', 1, '0 '), @(96, 'timer', 0, '0 '), @(97, 'note', 0, '0 '), @(98, 'figure', 0, '0 '), @(99, 'code', 0, '0 ')) {
        $id, $word, $live, $landmark = $case
        if (-not $english) { $word = if ($id -eq 99) { $plain } else { $group } }
        Assert-Equal (Kind-Of $id) "$word, $live, $landmark" "element $id says that it is $($case[1])"
    }
    Assert-Equal (Element-Left-Out 92).Current.LocalizedControlType $group 'a region without a name is only a group'
    Assert-True (-not (Element-Left-Out 92).Current.IsControlElement) 'and is left out'
    # The text of these is an element inside them, with an id that is 1 -shl 31 further. AutomationId has it without a sign.
    foreach ($case in @(94, '', 'Disk almost full'), @(95, 'Output', 'one'), @(96, '', '1:00')) {
        $id, $name, $text = $case
        $group = Element-Of $id; $inside = $walker.GetFirstChild($group)
        Assert-Equal $group.Current.Name $name "the name of element $id"
        Assert-Equal $inside.Current.Name $text "the text in element $id"
        Assert-Equal $inside.Current.ControlType ([System.Windows.Automation.ControlType]::Text) "it is a text element in $id"
        Assert-True ($null -eq $walker.GetNextSibling($inside)) "nothing else is in $id"
        Assert-True (-not (Has-Pattern $group 'Value')) "element $id does not have it as a value too"
    }
    Assert-True (-not (Has-Pattern (Element-Of 99) 'Value')) 'code is not said twice'

    # What a button opens is a word in English. It isn't in AriaProperties, because JAWS would no longer
    # say when the button is expanded or collapsed.
    foreach ($case in @(100, 'menu button'), @(101, 'button, opens dialog'), @(7, $button)) {
        $id, $word = $case
        if (-not $english) { $word = $button }
        Assert-Equal "$((Element-Of $id).Current.LocalizedControlType); $([Uia]::Property($pane, $id, 30102))" "$word; " "element $id says what it opens"
    }

    # Which way it goes, 1 for horizontal and 2 for vertical. Without the field it is the usual way for the role.
    foreach ($case in @(104, 2), @(105, 2), @(4, 1), @(3, 2), @(8, 0), @(7, 0)) {
        Assert-Equal "$([Uia]::Property($pane, $case[0], 30023))" "$($case[1])" "element $($case[0]) says which way it goes"
    }

    # What is busy, the language, which an option has from its list, and what a field controls.
    $busy = if ($english) { 'busy' } else { '' }
    Assert-Equal "$([Uia]::Property($pane, 3, 30026)); $([Uia]::Property($pane, 3, 30102))" "$busy; " 'a busy list says so'
    Assert-Equal "$([Uia]::Property($pane, 7, 30026))" '' 'and nothing else does'
    Assert-Equal "$([Uia]::Property($pane, 3, 30015)), $([Uia]::Property($pane, 11, 30015))" '1036, 1036' 'a list and its options are in French'
    Assert-Equal ([Uia]::Related($pane, 2, 30104)) 'osc508-3' 'a field says which list it controls'
    Assert-Equal ([Uia]::Related($pane, 7, 30104)) '' 'and a button controls nothing'

    # Closing, scrolling, and a program's own actions, which are buttons after what is in the element.
    Assert-True (-not (Has-Pattern (Element-Of 103) 'Window') -and -not (Has-Pattern (Element-Of 102) 'Scroll')) 'only what the program would do is offered'
    (Pattern-Of (Element-Of 102) 'Window').Close()
    Wait-For { (Asked) -match 'action 102 11\n' } 'closing a dialog dismisses it'
    $scroll = Pattern-Of (Element-Of 103) 'Scroll'
    Assert-True ($scroll.Current.VerticallyScrollable -and $scroll.Current.VerticalScrollPercent -eq 0) 'what can only go down is at the top'
    $scroll.ScrollVertical('LargeIncrement')
    Wait-For { (Asked) -match 'action 103 9\n' } 'scrolling asks the program for a page'
    $copy = $walker.GetFirstChild((Element-Of 103)); $print = $walker.GetNextSibling($copy)
    Assert-Equal "$($copy.Current.Name), $($print.Current.Name), $($null -eq $walker.GetNextSibling($print))" 'Copy, Print, True' 'custom actions are in the element'
    Assert-Equal $copy.Current.LocalizedControlType $button 'and are buttons'
    Assert-True (-not $copy.Current.IsKeyboardFocusable) 'that the program does not know'
    (Pattern-Of $print 'Invoke').Invoke()
    Wait-For { (Asked) -match 'action 103 12 9\n' } 'pressing one does the action'

    # Places. Rows are one cell apart, and a point finds what is there.
    $a = $alpha.Current.BoundingRectangle; $b = (Element-Of 11).Current.BoundingRectangle
    Assert-True ($a.Height -gt 5 -and $b.Top -eq $a.Bottom -and $b.Left -eq $a.Left -and $b.Width -eq $a.Width) 'an option is below the other'

    # The tree goes with the program, and the text comes back.
    Send-Text 'q'
    Wait-For { $null -eq (Element-Of 1) } 'the end of the tree'
    Wait-For { Has-Pattern ($automation::FromHandle($pane)) 'Text' } 'the text of the screen is back'
    Wait-For { (Pattern-Of ($automation::FromHandle($pane)) 'Text').DocumentRange.GetText(-1) -match 'bye' } 'what is on the screen'
    Assert-True ($alpha.Current.Name -cne 'alpha') 'an element of an ended program is empty'

    [OwnedTestWindows]::Post($window, 0x10, 0, 0)
    if (-not $proc.WaitForExit(15000)) { throw 'The app does not exit while a client holds its elements' }
    Assert-Equal $proc.ExitCode 0 'the app exits while a client holds its elements'
    $passed = $true
} finally {
    if ($proc) {
        $proc.Refresh()
        # Only terminate the process tree created above, never other instances.
        if (-not $proc.HasExited) { & taskkill.exe /PID $proc.Id /T /F 2>$null | Out-Null }
    }
    Complete-TestArtifacts $taskDir $passed
}
