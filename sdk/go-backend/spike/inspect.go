package main

import (
	"context"
	"fmt"
	"os"

	"github.com/tetratelabs/wazero"
)

func inspect() {
	ctx := context.Background()
	r := wazero.NewRuntime(ctx)
	defer r.Close(ctx)
	wasm, _ := os.ReadFile("harness.wasm")
	mod, err := r.CompileModule(ctx, wasm)
	if err != nil { panic(err) }
	for name, f := range mod.ExportedFunctions() {
		fmt.Printf("export %s params=%v results=%v\n", name, f.ParamTypes(), f.ResultTypes())
	}
}
