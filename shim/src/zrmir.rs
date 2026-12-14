//! The ZRMIR data model. `docs/ZRMIR.md` is the specification; `src/zrmir/schema.zig` is the same model on the reading side.
//!
//! Two conventions keep the JSON readable by `std.json` without custom code: tables are indexed by plain numbers, and an
//! enum that carries data never has a unit variant (`Return {}` instead of `Return`), so every such value is a one-key object.

use serde::Serialize;

pub const MAGIC: &str = "ZRMIR";
pub const VERSION: u32 = 13;

pub type FileId = u32;
pub type SpanId = u32;
pub type NamespaceId = u32;
pub type SubprogramId = u32;
pub type TypeId = u32;
pub type LayoutId = u32;
pub type FnAbiId = u32;
pub type FnAttrsId = u32;
pub type AllocId = u32;
pub type SymbolId = u32;
pub type BlockId = u32;
pub type LocalId = u32;
pub type ScopeId = u32;

#[derive(Serialize)]
pub struct Module {
    pub magic: &'static str,
    pub version: u32,
    pub crate_name: String,
    pub cgu_name: String,
    pub target: Target,
    pub panic_strategy: PanicStrategy,
    pub eh_personality: Option<String>,
    pub opt_level: OptLevel,
    pub overflow_checks: bool,
    pub default_visibility: Visibility,
    pub unwind_tables: UnwindTables,
    pub frame_pointer: FramePointer,
    pub stack_probes: StackProbes,
    pub no_redzone: bool,
    pub needs_plt: bool,
    pub all_executable: bool,
    pub direct_access_external_data: Option<bool>,
    pub debug: Option<Debug>,
    pub files: Vec<File>,
    pub spans: Vec<Span>,
    pub namespaces: Vec<Namespace>,
    pub subprograms: Vec<Subprogram>,
    pub types: Vec<Type>,
    pub layouts: Vec<Layout>,
    pub fn_abis: Vec<FnAbi>,
    pub fn_attrs: Vec<FnAttrs>,
    pub allocs: Vec<GlobalAlloc>,
    pub symbols: Vec<Symbol>,
    pub functions: Vec<Function>,
    pub statics: Vec<Static>,
    pub entry: Option<Entry>,
    pub allocator_shim: Vec<AllocatorShim>,
}

#[derive(Serialize)]
pub struct Target {
    pub triple: String,
    pub llvm_target: String,
    pub data_layout: String,
    pub cpu: String,
    pub features: String,
    pub relocation_model: RelocModel,
    pub tls_model: TlsModel,
    pub pointer_width: u32,
    pub c_int_width: u32,
    pub endian: Endian,
    pub is_like_darwin: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum RelocModel {
    Static,
    Pic,
    Pie,
    DynamicNoPic,
    Ropi,
    Rwpi,
    RopiRwpi,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum TlsModel {
    GeneralDynamic,
    LocalDynamic,
    InitialExec,
    LocalExec,
    Emulated,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Endian {
    Little,
    Big,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum PanicStrategy {
    Unwind,
    Abort,
    ImmediateAbort,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum OptLevel {
    None,
    Less,
    More,
    Aggressive,
    Size,
    SizeMin,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum UnwindTables {
    None,
    Sync,
    Async,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum FramePointer {
    MayOmit,
    NonLeaf,
    Always,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum StackProbes {
    None {},
    Inline {},
    Call { symbol: String },
    InlineOrCall { min_llvm_version: LlvmVersion, symbol: String },
}

#[derive(Serialize)]
pub struct LlvmVersion {
    pub major: u32,
    pub minor: u32,
    pub patch: u32,
}

#[derive(Serialize)]
pub struct Debug {
    pub level: DebugLevel,
    pub dwarf_version: u32,
    pub producer: String,
    pub unit_name: String,
    pub directory: String,
    pub split_inlining: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum DebugLevel {
    LineDirectivesOnly,
    LineTablesOnly,
    Limited,
    Full,
}

#[derive(Serialize)]
pub struct File {
    pub name: String,
    pub directory: String,
    pub hash: Option<FileHash>,
}

#[derive(Serialize)]
pub struct FileHash {
    pub kind: HashKind,
    pub value: String,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum HashKind {
    Md5,
    Sha1,
    Sha256,
}

#[derive(Serialize)]
pub struct Span {
    pub file: FileId,
    pub start_line: u32,
    pub start_col: u32,
    pub end_line: u32,
    pub end_col: u32,
}

#[derive(Serialize)]
pub struct Namespace {
    pub name: String,
    pub parent: Option<NamespaceId>,
}

#[derive(Serialize)]
pub struct Subprogram {
    pub name: String,
    pub linkage_name: LinkageName,
    pub namespace: NamespaceId,
    pub span: SpanId,
    pub local_to_unit: bool,
    pub no_return: bool,
    pub main: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum LinkageName {
    Symbol { id: SymbolId },
    Text { name: String },
}

// Types

#[derive(Serialize)]
pub struct Type {
    pub name: Option<String>,
    pub layout: Option<LayoutId>,
    pub kind: TypeKind,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum TypeKind {
    Bool {},
    Char {},
    Never {},
    Str {},
    Int { width: IntWidth },
    Uint { width: UintWidth },
    Float { width: FloatWidth },
    Adt { name: String, kind: AdtKind, variants: Vec<Variant>, pack: Option<u64>, simd: Option<SimdLanes> },
    Foreign { name: String },
    Array { elem: TypeId, len: u64 },
    Pat { base: TypeId },
    Slice { elem: TypeId },
    RawPtr { pointee: TypeId, mutable: bool },
    Ref { pointee: TypeId, mutable: bool },
    FnDef { name: String },
    FnPtr {},
    Closure { name: String },
    Coroutine { name: String },
    CoroutineClosure { name: String },
    CoroutineWitness { name: String },
    Dynamic {},
    Tuple { fields: Vec<TypeId> },
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum IntWidth {
    Isize,
    I8,
    I16,
    I32,
    I64,
    I128,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum UintWidth {
    Usize,
    U8,
    U16,
    U32,
    U64,
    U128,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum FloatWidth {
    F16,
    F32,
    F64,
    F128,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum AdtKind {
    Struct,
    Enum,
    Union,
}

#[derive(Serialize)]
pub struct Variant {
    pub name: String,
    pub discr: u128,
    pub fields: Vec<Field>,
}

#[derive(Serialize)]
pub struct Field {
    pub name: String,
    pub ty: TypeId,
}

/// The lanes of a `#[repr(simd)]` type. The layout of a packed one whose lane count is no power of two does not say.
#[derive(Serialize)]
pub struct SimdLanes {
    pub element: TypeId,
    pub count: u64,
}

// Layouts

#[derive(Serialize)]
pub struct Layout {
    pub size: u64,
    pub align: u64,
    pub uninhabited: bool,
    pub repr: ValueRepr,
    pub fields: FieldsShape,
    pub variants: VariantsShape,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ValueRepr {
    Scalar { scalar: Scalar },
    ScalarPair { a: Scalar, b: Scalar, b_offset: u64 },
    Vector { element: Scalar, count: u64 },
    Aggregate { sized: bool },
}

#[derive(Serialize)]
pub struct Scalar {
    pub primitive: Primitive,
    pub valid_range: Option<WrappingRange>,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Primitive {
    Bool {},
    Int { bits: u32, signed: bool },
    Float { format: FloatFormat },
    Pointer { address_space: u32 },
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum FloatFormat {
    F16,
    F16b,
    F32,
    F64,
    X87F80,
    F128,
    PpcF128,
}

#[derive(Serialize)]
pub struct WrappingRange {
    pub start: u128,
    pub end: u128,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum FieldsShape {
    Primitive {},
    Union { count: u64 },
    Array { stride: u64, count: u64 },
    Arbitrary { offsets: Vec<u64> },
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum VariantsShape {
    Empty {},
    Single { index: u32 },
    Multiple { tag: Scalar, tag_encoding: TagEncoding, tag_field: u32, variants: Vec<VariantLayout> },
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum TagEncoding {
    Direct {},
    Niche { untagged_variant: u32, first_niche_variant: u32, last_niche_variant: u32, niche_start: u128 },
}

#[derive(Serialize)]
pub struct VariantLayout {
    pub offsets: Vec<u64>,
}

// Function ABIs

#[derive(Serialize, Clone, PartialEq, Eq, Hash)]
pub struct FnAbi {
    pub conv: CallConv,
    pub c_variadic: bool,
    pub fixed_count: u32,
    pub can_unwind: bool,
    pub args: Vec<ArgAbi>,
    pub ret: ArgAbi,
}

#[derive(Serialize, Clone, PartialEq, Eq, Hash)]
pub struct ArgAbi {
    pub ty: TypeId,
    pub layout: LayoutId,
    pub mode: PassMode,
}

#[derive(Serialize, Clone, PartialEq, Eq, Hash)]
#[serde(rename_all = "snake_case")]
pub enum PassMode {
    Ignore {},
    Direct { attrs: ArgAttrs },
    Pair { a: ArgAttrs, b: ArgAttrs },
    Cast { pad_i32_count: u8, prefix: Vec<Reg>, rest_offset: Option<u64>, rest: Uniform, attrs: ArgAttrs },
    Indirect { attrs: ArgAttrs, address_space: Option<u32>, mode: IndirectMode },
    IndirectUnsized { attrs: ArgAttrs, meta_attrs: ArgAttrs },
}

#[derive(Serialize, Clone, PartialEq, Eq, Hash)]
pub struct ArgAttrs {
    pub flags: Vec<ArgFlag>,
    pub ext: ArgExtension,
    pub pointee_size: u64,
    pub pointee_align: Option<u64>,
}

#[derive(Serialize, Clone, PartialEq, Eq, Hash)]
#[serde(rename_all = "snake_case")]
pub enum ArgFlag {
    CapturesNone,
    CapturesAddress,
    CapturesReadOnly,
    NoAlias,
    NonNull,
    ReadOnly,
    InReg,
    NoUndef,
    Writable,
    NoFree,
}

#[derive(Serialize, Clone, PartialEq, Eq, Hash)]
#[serde(rename_all = "snake_case")]
pub enum ArgExtension {
    None,
    Zext,
    Sext,
}

#[derive(Serialize, Clone, PartialEq, Eq, Hash)]
#[serde(rename_all = "snake_case")]
pub enum IndirectMode {
    Pointer,
    OnStack,
    AmdgpuKernelArg,
}

#[derive(Serialize, Clone, PartialEq, Eq, Hash)]
pub struct Reg {
    pub kind: RegKind,
    pub size: u64,
}

#[derive(Serialize, Clone, PartialEq, Eq, Hash)]
#[serde(rename_all = "snake_case")]
pub enum RegKind {
    Integer,
    Float,
    Vector,
}

#[derive(Serialize, Clone, PartialEq, Eq, Hash)]
pub struct Uniform {
    pub unit: Reg,
    pub total: u64,
    pub is_consecutive: bool,
}

#[derive(Serialize, Clone, PartialEq, Eq, Hash)]
#[serde(rename_all = "snake_case")]
pub enum CallConv {
    C,
    Rust,
    Cold,
    PreserveMost,
    PreserveAll,
    PreserveNone,
    Tail,
    Custom,
    Swift,
    ArmAapcs,
    CCmseNonSecureCall,
    CCmseNonSecureEntry,
    Msp430Intr,
    PtxKernel,
    GpuKernel,
    X86Fastcall,
    X86Intr,
    X86Stdcall,
    X86ThisCall,
    X86VectorCall,
    X86_64SysV,
    X86_64Win64,
    AvrInterrupt,
    AvrNonBlockingInterrupt,
    RiscvInterrupt,
}

// Constants and global memory

/// Bytes with the pointers in them: the value of a constant, or the contents of a global allocation.
#[derive(Serialize)]
pub struct Memory {
    pub bytes: String,
    pub relocs: Vec<Reloc>,
}

#[derive(Serialize)]
pub struct Allocation {
    pub align: u64,
    pub mutable: bool,
    pub memory: Memory,
}

#[derive(Serialize)]
pub struct Reloc {
    pub offset: u64,
    pub alloc: AllocId,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum GlobalAlloc {
    Memory(Allocation),
    Function { symbol: SymbolId },
    Static { symbol: SymbolId },
    Vtable { ty: TypeId, alloc: AllocId },
    TypeId { ty: TypeId, hash: u128 },
}

#[derive(Serialize)]
pub struct Const {
    pub ty: TypeId,
    pub value: ConstValue,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ConstValue {
    ZeroSized {},
    Memory(Memory),
}

// Function attributes

#[derive(Serialize, Clone, PartialEq, Eq, Hash)]
pub struct FnAttrs {
    pub inline: InlineAttr,
    pub requires_inline: bool,
    pub optimize: OptimizeAttr,
    pub flags: Vec<FnFlag>,
    pub alloc_zeroed_variant: Option<String>,
    pub target_features: Vec<String>,
    pub alignment: Option<u64>,
    pub link_section: Option<String>,
}

#[derive(Serialize, Clone, PartialEq, Eq, Hash)]
#[serde(rename_all = "snake_case")]
pub enum InlineAttr {
    None,
    Hint,
    Always,
    Force,
    Never,
}

#[derive(Serialize, Clone, PartialEq, Eq, Hash)]
#[serde(rename_all = "snake_case")]
pub enum OptimizeAttr {
    Default,
    None,
    Size,
    Speed,
}

#[derive(Serialize, Clone, PartialEq, Eq, Hash)]
#[serde(rename_all = "snake_case")]
pub enum FnFlag {
    Cold,
    FfiPure,
    FfiConst,
    Allocator,
    AllocatorZeroed,
    Reallocator,
    Deallocator,
    NoBuiltins,
}

// Items

#[derive(Serialize)]
pub struct Symbol {
    pub name: String,
    pub kind: SymbolKind,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum SymbolKind {
    Fn { abi: FnAbiId, attrs: FnAttrsId },
    Static { thread_local: bool },
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Linkage {
    External,
    AvailableExternally,
    LinkOnceAny,
    LinkOnceOdr,
    WeakAny,
    WeakOdr,
    Internal,
    ExternalWeak,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Visibility {
    Default,
    Hidden,
    Protected,
}

#[derive(Serialize)]
pub struct Function {
    pub symbol: SymbolId,
    pub linkage: Linkage,
    pub visibility: Visibility,
    pub track_caller: bool,
    pub subprogram: Option<SubprogramId>,
    pub body: Body,
}

#[derive(Serialize)]
pub struct Static {
    pub symbol: SymbolId,
    pub linkage: Linkage,
    pub visibility: Visibility,
    pub link_section: Option<String>,
    pub used: Used,
    pub init: Allocation,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Used {
    None,
    Compiler,
    Linker,
}

#[derive(Serialize)]
pub struct Entry {
    pub name: String,
    pub main: SymbolId,
    pub start: SymbolId,
    pub sigpipe: u8,
}

#[derive(Serialize)]
pub struct AllocatorShim {
    pub name: String,
    pub forwards_to: Option<String>,
    pub params: Vec<AllocatorParam>,
    pub ret: AllocatorReturn,
    pub special: Option<FnFlag>,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum AllocatorParam {
    Usize,
    Ptr,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum AllocatorReturn {
    Ptr,
    Unit,
    Never,
}

// Bodies

#[derive(Serialize)]
pub struct Body {
    pub span: SpanId,
    pub arg_count: u32,
    pub spread_arg: Option<LocalId>,
    pub locals: Vec<Local>,
    pub scopes: Vec<Scope>,
    pub blocks: Vec<Block>,
}

#[derive(Serialize)]
pub struct Scope {
    pub span: SpanId,
    pub parent: Option<ScopeId>,
    pub inlined: Option<Inlined>,
}

#[derive(Serialize)]
pub struct Inlined {
    pub callee: SubprogramId,
    pub call_site: SpanId,
}

#[derive(Serialize)]
pub struct Local {
    pub ty: TypeId,
}

#[derive(Serialize)]
pub struct Block {
    pub cleanup: bool,
    pub statements: Vec<Statement>,
    pub terminator: Terminator,
}

#[derive(Serialize)]
pub struct Statement {
    pub span: SpanId,
    pub scope: Option<ScopeId>,
    pub kind: StatementKind,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum StatementKind {
    Assign { place: Place, rvalue: Rvalue },
    SetDiscriminant { place: Place, variant: u32 },
    StorageLive(LocalId),
    StorageDead(LocalId),
    Assume(Operand),
    CopyNonoverlapping { src: Operand, dst: Operand, count: Operand },
}

#[derive(Serialize)]
pub struct Place {
    pub local: LocalId,
    pub projection: Vec<ProjectionElem>,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ProjectionElem {
    Deref {},
    Field { index: u32, ty: TypeId },
    Index { local: LocalId },
    ConstantIndex { offset: u64, min_length: u64, from_end: bool },
    Subslice { from: u64, to: u64, from_end: bool },
    Downcast { variant: u32 },
    OpaqueCast { ty: TypeId },
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Operand {
    Copy(Place),
    Move(Place),
    Constant(Const),
    RuntimeChecks { kind: RuntimeCheck, value: bool },
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum RuntimeCheck {
    UbChecks,
    ContractChecks,
    OverflowChecks,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Rvalue {
    Use(Operand),
    Repeat { operand: Operand, count: u64 },
    Ref { kind: BorrowKind, place: Place },
    Reborrow { ty: TypeId, mutable: bool, place: Place },
    AddressOf { kind: RawPtrKind, place: Place },
    ThreadLocalRef { symbol: SymbolId },
    Len(Place),
    Cast { kind: CastKind, operand: Operand, ty: TypeId },
    BinaryOp { op: BinOp, left: Operand, right: Operand },
    CheckedBinaryOp { op: BinOp, left: Operand, right: Operand },
    UnaryOp { op: UnOp, operand: Operand },
    Discriminant(Place),
    Aggregate { kind: AggregateKind, ty: TypeId, operands: Vec<Operand> },
    CopyForDeref(Place),
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum BorrowKind {
    Shared,
    Fake,
    Mut,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum RawPtrKind {
    Const,
    Mut,
    FakeForPtrMetadata,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum CastKind {
    PointerExposeAddress {},
    PointerWithExposedProvenance {},
    ReifyFnPointer { symbol: SymbolId },
    UnsafeFnPointer {},
    ClosureFnPointer { symbol: SymbolId },
    MutToConstPointer {},
    ArrayToPointer {},
    Unsize { metadata: UnsizeMetadata },
    IntToInt {},
    FloatToInt {},
    FloatToFloat {},
    IntToFloat {},
    PtrToPtr {},
    FnPtrToPtr {},
    Transmute {},
    BoxDerefTransmute {},
    Subtype {},
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum UnsizeMetadata {
    Length { count: u64 },
    Vtable { alloc: AllocId },
    Upcast { slot: Option<u64> },
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum BinOp {
    Add,
    AddUnchecked,
    Sub,
    SubUnchecked,
    Mul,
    MulUnchecked,
    Div,
    Rem,
    BitXor,
    BitAnd,
    BitOr,
    Shl,
    ShlUnchecked,
    Shr,
    ShrUnchecked,
    Eq,
    Lt,
    Le,
    Ne,
    Ge,
    Gt,
    Cmp,
    Offset,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum UnOp {
    Not,
    Neg,
    PtrMetadata,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum AggregateKind {
    Array {},
    Tuple {},
    Adt { variant: u32, active_field: Option<u32> },
    Closure {},
    Coroutine {},
    CoroutineClosure {},
    RawPtr {},
}

#[derive(Serialize)]
pub struct Terminator {
    pub span: SpanId,
    pub scope: Option<ScopeId>,
    pub kind: TerminatorKind,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum TerminatorKind {
    Goto { target: BlockId },
    SwitchInt { discr: Operand, branches: Vec<SwitchBranch>, otherwise: BlockId },
    Resume {},
    Abort { panic: SymbolId },
    Return {},
    Unreachable {},
    Drop { place: Place, glue: DropGlue, target: BlockId, unwind: UnwindAction },
    Call {
        func: Operand,
        callee: Callee,
        abi: Option<FnAbiId>,
        rust_call: bool,
        fn_span: SpanId,
        caller_location: Option<CallerLocation>,
        args: Vec<Operand>,
        destination: Place,
        target: Option<BlockId>,
        unwind: UnwindAction,
    },
    Assert {
        cond: Operand,
        expected: bool,
        msg: AssertMessage,
        panic: SymbolId,
        caller_location: CallerLocation,
        target: BlockId,
        unwind: UnwindAction,
    },
    InlineAsm {
        template: String,
        /// The template assembles to nothing and every operand is a register (§10 of `docs/ZRMIR.md`).
        instruction_free: bool,
        /// Only a pure, nomem block may be replaced by ordinary copies without an optimization barrier.
        can_elide: bool,
        operands: Vec<InlineAsmOperand>,
        options: String,
        line_spans: String,
        destination: Option<BlockId>,
        unwind: UnwindAction,
    },
}

#[derive(Serialize)]
pub struct SwitchBranch {
    pub value: u128,
    pub target: BlockId,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum UnwindAction {
    Continue {},
    Unreachable {},
    Terminate { panic: SymbolId },
    Cleanup { target: BlockId },
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum DropGlue {
    None {},
    Direct { symbol: SymbolId },
    Virtual { abi: FnAbiId },
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Callee {
    Direct { symbol: SymbolId },
    Intrinsic { name: String, generic_args: Vec<GenericArg>, fallback: Option<SymbolId> },
    LlvmIntrinsic { name: String },
    Virtual { index: u64 },
    Indirect {},
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum GenericArg {
    Lifetime {},
    Type { ty: TypeId },
    Const(Const),
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum CallerLocation {
    Inherited {},
    Const(Const),
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum AssertMessage {
    BoundsCheck { len: Operand, index: Operand },
    Overflow { op: BinOp, left: Operand, right: Operand },
    OverflowNeg { operand: Operand },
    DivisionByZero { operand: Operand },
    RemainderByZero { operand: Operand },
    ResumedAfterReturn { coroutine: CoroutineKind },
    ResumedAfterPanic { coroutine: CoroutineKind },
    ResumedAfterDrop { coroutine: CoroutineKind },
    MisalignedPointerDereference { required: Operand, found: Operand },
    NullPointerDereference {},
    NullReferenceConstructed {},
    InvalidEnumConstruction { operand: Operand },
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum CoroutineKind {
    Coroutine,
    Async,
    Gen,
    AsyncGen,
}

#[derive(Serialize)]
pub struct InlineAsmOperand {
    pub in_value: Option<Operand>,
    pub out_place: Option<Place>,
    pub raw: String,
}
