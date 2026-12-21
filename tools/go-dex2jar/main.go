package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"encoding/json"
	"unsafe"

	"github.com/yaklang/javajive/dex2jar"
)

//export ConvertDexToJar
func ConvertDexToJar(src, dst *C.char) *C.char {
	// FailureRecover：容忍 R8 混淆产生的孤立 AnnotationDefault / 签名不匹配 /
	// 损坏 DEX 条目，降级为 warning 而不是整包失败（与 Java dex2jar 行为对齐）。
	detailed, err := dex2jar.DexFileToJarWithOptions(
		C.GoString(src),
		C.GoString(dst),
		dex2jar.ConvertOptions{
			Input:  dex2jar.Options{},
			Policy: dex2jar.FailureRecover,
		},
	)
	result := map[string]interface{}{
		"ok":     err == nil,
		"status": detailed.Status,
		"report": detailed.Summary,
	}
	if err != nil {
		result["error"] = err.Error()
	}
	if len(detailed.Diagnostics) > 0 {
		limit := len(detailed.Diagnostics)
		if limit > 5 {
			limit = 5
		}
		result["diagnostics"] = detailed.Diagnostics[:limit]
	}
	result["stubbed_classes"] = detailed.StubbedClasses
	result["omitted_classes"] = detailed.OmittedClasses
	result["dropped_attributes"] = detailed.DroppedAttributes
	b, _ := json.Marshal(result)
	return (*C.char)(C.CBytes(b))
}

//export FreeString
func FreeString(p *C.char) {
	C.free(unsafe.Pointer(p))
}

func main() {}
