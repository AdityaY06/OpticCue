# Generates the @main test runner for scripts/run-tests.sh: one call per `func test…()` in Tests/*.swift.

import re,glob,sys
S=sys.argv[1]
calls=[]
for f in sorted(glob.glob(S+'/T_*.swift')):
    src=open(f).read()
    cls=re.search(r'class (\w+): XCTestCase',src).group(1)
    for m in re.finditer(r'func (test\w+)\(\)\s*(async)?\s*(throws)?',src):
        name,a,t=m.groups()
        calls.append((f"{cls}.{name}",("try " if t else "")+("await " if a else "")+f"{cls}().{name}()",bool(t)))
parts=[]
for i,(n,c,t) in enumerate(calls):
    run=f'do {{ {c} }} catch {{ shimFail("threw \\(error)", #filePath, #line) }}' if t else c
    parts.append(f'''        shimCurrentTest = "{n}"; total += 1
        let before{i} = shimFailures.count
        {run}
        print(shimFailures.count == before{i} ? "  ✓ {n}" : "  ✗ {n}")''')
open(S+'/ZZ_Runner.swift','w').write('import Foundation\n@main\nstruct TestRunner {\n    @MainActor static func main() async {\n        var total = 0\n'+"\n".join(parts)+'''
        print("\\n\\(total) tests, \\(shimFailures.count) failure(s)")
        shimFailures.forEach { print("FAIL", $0) }
        exit(shimFailures.isEmpty ? 0 : 1)
    }
}
''')
