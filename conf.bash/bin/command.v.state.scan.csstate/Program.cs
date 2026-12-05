// csstate - inventory every piece of per-process mutable state in a C# tree.
//
// Answers "which places hold state that a second replica would not see", which
// is the question behind moving state into ICache. Roslyn syntax trees only:
// no compilation, no MSBuild, no solution load, so it runs on any checkout in
// seconds and cannot be defeated by a project that does not build.
//
//   csstate <root> [--csv out.csv] [--include-tests]
//
// Reported kinds
//   static-mutable-field     static field, not const, not readonly
//   static-readonly-mutable  static readonly of a mutable/lazy/collection type
//   static-prop-setter       static property with a setter
//   threadstatic             [ThreadStatic] / AsyncLocal / ThreadLocal
//   static-event             static event - handler list is per process
//   singleton-instance-state mutable instance field of a DI singleton: one copy
//                            per process, exactly like a static, and the reason
//                            RunningWorkflows-shaped classes are invisible to a
//                            static-only scan
using System.Text;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;

var root = args.Length > 0 ? args[0] : ".";
var csv = Array.IndexOf(args, "--csv") is var ci && ci >= 0 ? args[ci + 1] : null;
var includeTests = args.Contains("--include-tests");

// Types whose contents can change even when the field itself is readonly.
string[] mutableTypes =
[
    "Dictionary", "ConcurrentDictionary", "List", "HashSet", "ConcurrentBag",
    "ConcurrentQueue", "Queue", "Stack", "SortedList", "SortedDictionary",
    "ObservableCollection", "MemoryCache", "Lazy", "ConditionalWeakTable",
    "ConcurrentStack", "BlockingCollection", "Hashtable", "ArrayList",
];

bool IsMutableType(TypeSyntax? t)
{
    if (t is null) return false;
    var s = t.ToString();
    if (s.EndsWith("[]")) return true;
    return mutableTypes.Any(m => s.StartsWith(m + "<") || s == m ||
                                 s.Contains("." + m + "<") || s.EndsWith("." + m));
}

var files = Directory.EnumerateFiles(root, "*.cs", SearchOption.AllDirectories)
    .Where(f => !f.Contains("/obj/") && !f.Contains("/bin/") &&
                !f.EndsWith(".Designer.cs") && !f.EndsWith(".g.cs") &&
                !f.EndsWith("AssemblyInfo.cs"))
    .Where(f => includeTests || !IsTestPath(f))
    .ToArray();

// A path segment that is "test"/"tests" or ends in ".test"/".tests", whatever
// the casing: Tests/, ai.common.core.tests/, IM.Core.BLL.Test/, TestProjects/.
bool IsTestPath(string path)
{
    foreach (var segment in path.Split(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar))
    {
        if (segment.Equals("test", StringComparison.OrdinalIgnoreCase) ||
            segment.Equals("tests", StringComparison.OrdinalIgnoreCase) ||
            segment.Equals("TestProjects", StringComparison.OrdinalIgnoreCase) ||
            segment.EndsWith(".test", StringComparison.OrdinalIgnoreCase) ||
            segment.EndsWith(".tests", StringComparison.OrdinalIgnoreCase)) return true;
    }
    return false;
}

// Pass 1: every type the container is told to keep for the life of the process.
// AddSingleton<IFoo, Foo>, AddSingleton<Foo>, AddSingleton(typeof(Foo)),
// TryAddSingleton, AddHostedService - all of them mean "one instance per replica".
var singletons = new HashSet<string>(StringComparer.Ordinal);
var regLock = new object();
Parallel.ForEach(files, file =>
{
    string text;
    try { text = File.ReadAllText(file); } catch { return; }
    if (!text.Contains("Singleton", StringComparison.Ordinal) &&
        !text.Contains("AddHostedService", StringComparison.Ordinal)) return;

    var found = new List<string>();
    foreach (var inv in CSharpSyntaxTree.ParseText(text, path: file).GetRoot()
                 .DescendantNodes().OfType<InvocationExpressionSyntax>())
    {
        if (inv.Expression is not MemberAccessExpressionSyntax ma) continue;
        var call = ma.Name.Identifier.Text;
        if (call is not ("AddSingleton" or "TryAddSingleton" or "AddHostedService" or
                         "TryAddEnumerable")) continue;
        if (ma.Name is GenericNameSyntax g)
            foreach (var t in g.TypeArgumentList.Arguments)
                found.Add(t.ToString().Split('.').Last().Split('<')[0]);
        foreach (var a in inv.ArgumentList.Arguments)
            if (a.Expression is TypeOfExpressionSyntax to)
                found.Add(to.Type.ToString().Split('.').Last().Split('<')[0]);
    }
    if (found.Count > 0) lock (regLock) foreach (var f in found) singletons.Add(f);
});

var rows = new List<string[]>();
var lockObj = new object();

Parallel.ForEach(files, file =>
{
    string text;
    try { text = File.ReadAllText(file); } catch { return; }
    var wantsCache = text.Contains("CacheManager", StringComparison.Ordinal) || text.Contains("MemoryCache", StringComparison.Ordinal) || text.Contains("HttpRuntime.Cache", StringComparison.Ordinal);
    var maybeSingleton = singletons.Count > 0 &&
        singletons.Any(s => text.Contains("class " + s, StringComparison.Ordinal));
    if (!maybeSingleton && !wantsCache && !text.Contains("??", StringComparison.Ordinal) && !text.Contains("== null", StringComparison.Ordinal) &&
        !text.Contains("static", StringComparison.Ordinal) &&
        !text.Contains("AsyncLocal", StringComparison.Ordinal)) return;

    var tree = CSharpSyntaxTree.ParseText(text, path: file);
    var node = tree.GetRoot();
    var local = new List<string[]>();

    void Add(SyntaxNode n, string kind, string type, string name, string cls, string extra)
    {
        var line = n.GetLocation().GetLineSpan().StartLinePosition.Line + 1;
        local.Add([Path.GetRelativePath(root, file), line.ToString(), kind, cls, name, type, extra]);
    }

    string ClassOf(SyntaxNode n) =>
        n.Ancestors().OfType<TypeDeclarationSyntax>().FirstOrDefault()?.Identifier.Text ?? "-";

    // A field is only interesting if something can write it after startup, or if
    // the value it points at can be mutated. Const is neither.
    foreach (var f in node.DescendantNodes().OfType<FieldDeclarationSyntax>())
    {
        var mods = f.Modifiers.Select(m => m.Text).ToHashSet();
        var attrs = f.AttributeLists.SelectMany(a => a.Attributes)
                     .Select(a => a.Name.ToString()).ToArray();
        var type = f.Declaration.Type.ToString();
        var isThreadState = attrs.Any(a => a.Contains("ThreadStatic")) ||
                            type.StartsWith("AsyncLocal") || type.StartsWith("ThreadLocal");
        if (!mods.Contains("static") && !isThreadState) continue;
        if (mods.Contains("const")) continue;

        foreach (var v in f.Declaration.Variables)
        {
            var init = v.Initializer?.Value.ToString() ?? "";
            var extra = init.Length > 60 ? init[..60] + "..." : init;
            var name = v.Identifier.Text;
            if (isThreadState)
                Add(v, "threadstatic", type, name, ClassOf(f), extra);
            else if (!mods.Contains("readonly"))
                Add(v, "static-mutable-field", type, name, ClassOf(f), extra);
            else if (IsMutableType(f.Declaration.Type))
                Add(v, "static-readonly-mutable", type, name, ClassOf(f), extra);
        }
    }

    foreach (var p in node.DescendantNodes().OfType<PropertyDeclarationSyntax>())
    {
        if (!p.Modifiers.Any(m => m.Text == "static")) continue;
        var hasSetter = p.AccessorList?.Accessors.Any(a =>
                            a.Kind() is SyntaxKind.SetAccessorDeclaration or
                                        SyntaxKind.InitAccessorDeclaration) ?? false;
        // An expression-bodied static property over a mutable type is still shared
        // state if it hands out the same instance.
        if (hasSetter)
            Add(p, "static-prop-setter", p.Type.ToString(), p.Identifier.Text, ClassOf(p), "");
        else if (p.AccessorList is null && IsMutableType(p.Type))
            Add(p, "static-readonly-mutable", p.Type.ToString(), p.Identifier.Text, ClassOf(p), "expr-bodied");
    }

    // Instance state of a singleton is process state. Only mutable holders count:
    // an injected IRepository is a dependency, a ConcurrentDictionary is a cache.
    foreach (var decl in node.DescendantNodes().OfType<TypeDeclarationSyntax>())
    {
        if (!singletons.Contains(decl.Identifier.Text)) continue;
        foreach (var f in decl.Members.OfType<FieldDeclarationSyntax>())
        {
            var mods = f.Modifiers.Select(m => m.Text).ToHashSet();
            if (mods.Contains("static") || mods.Contains("const")) continue;
            if (!IsMutableType(f.Declaration.Type)) continue;
            foreach (var v in f.Declaration.Variables)
                Add(v, "singleton-instance-state", f.Declaration.Type.ToString(),
                    v.Identifier.Text, decl.Identifier.Text, "DI singleton");
        }
        foreach (var p in decl.Members.OfType<PropertyDeclarationSyntax>())
        {
            if (p.Modifiers.Any(m => m.Text == "static")) continue;
            var hasSetter = p.AccessorList?.Accessors.Any(a =>
                a.Kind() is SyntaxKind.SetAccessorDeclaration) ?? false;
            if (!IsMutableType(p.Type) && !hasSetter) continue;
            if (!IsMutableType(p.Type)) continue;
            Add(p, "singleton-instance-state", p.Type.ToString(), p.Identifier.Text,
                decl.Identifier.Text, "DI singleton");
        }
    }

    // Lazy memo fields: a private instance field that a property getter fills on
    // first read (`_x ??= Load()`, `if (_x == null) _x = Load()`). Not process
    // state, but the same defect class - the memo outlives the change that should
    // have dropped it, and nothing outside this object can invalidate it.
    foreach (var decl in node.DescendantNodes().OfType<TypeDeclarationSyntax>())
    {
        var memoNames = new Dictionary<string, PropertyDeclarationSyntax>();
        foreach (var p in decl.Members.OfType<PropertyDeclarationSyntax>())
        {
            var getter = p.AccessorList?.Accessors.FirstOrDefault(
                a => a.Kind() == SyntaxKind.GetAccessorDeclaration);
            var body = (SyntaxNode?)getter?.Body ?? getter?.ExpressionBody;
            if (body is null) continue;
            var src = body.ToString();
            if (!src.Contains("??") && !src.Contains("== null") && !src.Contains("is null"))
                continue;
            foreach (var id in body.DescendantNodes().OfType<IdentifierNameSyntax>())
                memoNames[id.Identifier.Text] = p;
        }
        if (memoNames.Count == 0) continue;
        foreach (var f in decl.Members.OfType<FieldDeclarationSyntax>())
        {
            var mods = f.Modifiers.Select(m => m.Text).ToHashSet();
            if (mods.Contains("static") || mods.Contains("const") || mods.Contains("readonly"))
                continue;
            foreach (var v in f.Declaration.Variables)
            {
                if (!memoNames.TryGetValue(v.Identifier.Text, out var prop)) continue;
                Add(v, "instance-memo-field", f.Declaration.Type.ToString(),
                    v.Identifier.Text, decl.Identifier.Text, "filled by " + prop.Identifier.Text);
            }
        }
    }

    // Every call into a cache that lives in this process. These are not
    // declarations, they are the edit sites of an ICache migration: the value is
    // already treated as a cache, it is just the wrong cache.
    foreach (var inv in node.DescendantNodes().OfType<InvocationExpressionSyntax>())
    {
        if (inv.Expression is not MemberAccessExpressionSyntax ma) continue;
        var recv = ma.Expression.ToString();
        var recvTail = recv.Split('.').Last();
        var isLocal =
            recvTail is "CacheManager" or "MemoryCache" or "LocalCacheService" ||
            recv.Contains("HttpRuntime.Cache") || recv.Contains("HttpContext.Current.Cache") ||
            recvTail.EndsWith("_localCache") || recvTail is "_memoryCache" or "_cache";
        if (!isLocal) continue;
        var call = ma.Name.Identifier.Text;
        if (call is not ("Get" or "Add" or "Set" or "Remove" or "Clear" or "TryGetValue"
                         or "GetOrAdd" or "GetOrCreate" or "GetOrCreateAsync" or "Insert"))
            continue;
        Add(inv, "local-cache-call", recvTail, call, ClassOf(inv),
            inv.ArgumentList.Arguments.FirstOrDefault()?.ToString() is { } a
                ? (a.Length > 50 ? a[..50] : a) : "");
    }

    foreach (var e in node.DescendantNodes().OfType<EventFieldDeclarationSyntax>())
    {
        if (!e.Modifiers.Any(m => m.Text == "static")) continue;
        foreach (var v in e.Declaration.Variables)
            Add(v, "static-event", e.Declaration.Type.ToString(), v.Identifier.Text, ClassOf(e), "");
    }

    if (local.Count > 0) lock (lockObj) rows.AddRange(local);
});

var byKind = rows.GroupBy(r => r[2]).OrderByDescending(g => g.Count());
Console.WriteLine($"{files.Length} files scanned, {rows.Count} sites");
foreach (var g in byKind) Console.WriteLine($"  {g.Count(),6}  {g.Key}");

Console.WriteLine("\ntop projects by site count");
foreach (var g in rows.GroupBy(r => r[0].Split('/')[0])
                      .OrderByDescending(g => g.Count()).Take(15))
    Console.WriteLine($"  {g.Count(),6}  {g.Key}");

if (csv is not null)
{
    var sb = new StringBuilder("file,line,kind,class,name,type,init\n");
    foreach (var r in rows.OrderBy(r => r[0]).ThenBy(r => int.Parse(r[1])))
        sb.AppendLine(string.Join(",", r.Select(c => '"' + c.Replace("\"", "\"\"") + '"')));
    File.WriteAllText(csv, sb.ToString());
    Console.WriteLine($"\nwrote {csv}");
}
