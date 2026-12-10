// gsc: experimental Go-subset frontend for the RIR3 toolchain.
//
// This is the host-side prototype.  It emits the same 20-byte instruction
// records as RIR2, with the RIR3 header and the four GC opcodes that rvm
// understands.  It deliberately uses go/parser + go/types so the accepted
// syntax is real Go, not a lookalike, and rejects everything it cannot lower.
package main

// RIR2 opcodes.  The order is the ABI shared with csc/rvm/rcc; do not renumber.
const (
	opCONST = iota
	opMOV
	opADD
	opSUB
	opMUL
	opDIV
	opLT
	opGT
	opEQ
	opJZ
	opJMP
	opRET
	opHALT
	opLOADG
	opSTOREG
	opLOADA
	opSTOREA
	opPRINT
	opARG
	opCALL
	opLOADL
	opSTOREL
	opINC
	opDEC
	opADDI
	opSUBI
	opMULI
	opJLT
	opJGE
	opJGT
	opJLE
	opJEQ
	opJNE
	opJLT_I
	opJGE_I
	opJGT_I
	opJLE_I
	opJEQ_I
	opJNE_I
	opSTOREA_I
	opNOP
	opPRINTS
	opPRINTN
	opPRINTV
	opNATIVE
	opNATIVER
	opLOADD
	opSTORED
	opSHLI
	opSHRI
	opFMUL
	opFDIV
	opPRINTFIX
	opPRINTFIXV
	opBOUNDS
	opPRINTFIXN
	opMOD
	opLOADB
	opSTOREB
	opSTRCPY
	opSTRCAT
	opSTRLEN
	opSTRCMP
	opATOI
	opPRINTSTR
	opNE
	opLE
	opGE
	opNATIVEC
	// RIR3
	opALLOC
	opMEMCPY
	opMEMSET
	opPANIC
	opAND
	opOR
	opXOR
	opANDNOT
	opSHL
	opSHR
	opSTRJOIN
	opSTRSLICE
	opPUTCHAR
	opCALLR
	opPANICSET
	opPANICJ
	opRECOVER
	opPANICEND
	opSTRALLOC
	opSTRTOP
	opSTRSETTOP
)

type ins struct {
	op, a, b, c, d int32
}

type image struct {
	code      []ins
	funcPC    []int32
	strpool   []byte
	arena     []byte
	heapWords int
	hbase     int
	entry     int32
}
