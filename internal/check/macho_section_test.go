// Check target-specific section placement before constructing LLVM IR.
package check

import "testing"

func TestMachOSection(t *testing.T) {
	for _, tc := range []struct {
		name string
		code bool
		want string
	}{
		{".boot", true, "__TEXT,.boot"},
		{".table", false, "__DATA,.table"},
		{"__CUSTOM,entries", false, "__CUSTOM,entries"},
		{"__TEXT,foo,regular,pure_instructions", true, "__TEXT,foo,regular,pure_instructions"},
		{"0123456789abcdef", false, "__DATA,0123456789abcdef"},
		{"0123456789abcdef0", false, ""},
		{"0123456789abcdef0,t", false, ""},
		{",missing", false, ""},
		{"__TEXT,", true, ""},
		{"__TEXT,,regular", true, ""},
	} {
		got, ok := machOSection(tc.name, tc.code)
		if ok != (tc.want != "") || ok && tc.want != got {
			t.Errorf("machOSection(%q, %t) = %q, %t, want %q", tc.name, tc.code, got, ok, tc.want)
		}
	}
}
