// SPDX-License-Identifier: MIT
// LLVM New Pass Manager plugin: deterministic backward-branch & function-entry counter pass.
//
// For every non-runtime function, instruments:
//   1. Function entry (bounds recursion / call chains).
//   2. Every loop header targeted by a dominator backedge (bounds all loops).
//
// Each instrumented site executes a 4-instruction fast path:
//   int64_t b = __det_budget - 1;
//   __det_budget = b;
//   if (__builtin_expect(b <= 0, 0)) __det_quantum_trap();
//
// The slow path calls __det_quantum_trap() (cold, noinline), which issues an HVC #0x4445
// hypercall into the Apple Silicon Hypervisor.framework VMM to advance virtual time,
// deliver deterministic virtual timer interrupts, and refill __det_budget.
#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/ADT/SmallVector.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/MDBuilder.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/PassManager.h"
#include "llvm/Passes/PassBuilder.h"
#if __has_include("llvm/Plugins/PassPlugin.h")
#include "llvm/Plugins/PassPlugin.h"
#else
#include "llvm/Passes/PassPlugin.h"
#endif
#include "llvm/Support/raw_ostream.h"
#include "llvm/Transforms/Utils/BasicBlockUtils.h"

using namespace llvm;

namespace {

static bool shouldSkipFunction(const Function &F) {
  if (F.isDeclaration())
    return true;
  if (F.hasFnAttribute(Attribute::Naked))
    return true;
  if (F.hasFnAttribute("det-no-instrument"))
    return true;
  StringRef Name = F.getName();
  if (Name.starts_with("__det_") || Name.starts_with("_det_") ||
      Name.starts_with("llvm."))
    return true;
  return false;
}

static void instrumentBlock(BasicBlock *BB, GlobalVariable *BudgetGV,
                            FunctionCallee TrapFn, MDNode *UnlikelyWeights) {
  auto InsertIt = BB->getFirstInsertionPt();
  if (InsertIt == BB->end())
    return;
  Instruction *SplitPt = &*InsertIt;

  LLVMContext &Ctx = BB->getContext();
  Type *I64Ty = Type::getInt64Ty(Ctx);

  // Split BB right before SplitPt: BB will hold the decrement+branch, ContBB holds original body.
  BasicBlock *ContBB = SplitBlock(BB, SplitPt);
  BasicBlock *TrapBB = BasicBlock::Create(Ctx, "det.trap", BB->getParent(), ContBB);

  // Replace the unconditional branch created by SplitBlock with our budget check.
  Instruction *OldBr = BB->getTerminator();
  IRBuilder<> B(OldBr);

  Value *Cur = B.CreateLoad(I64Ty, BudgetGV, "det.b");
  Value *Next = B.CreateSub(Cur, ConstantInt::get(I64Ty, 1), "det.b.next");
  B.CreateStore(Next, BudgetGV);
  Value *Hit = B.CreateICmpSLE(Next, ConstantInt::get(I64Ty, 0), "det.hit");

  BranchInst *CondBr = B.CreateCondBr(Hit, TrapBB, ContBB);
  CondBr->setMetadata(LLVMContext::MD_prof, UnlikelyWeights);
  OldBr->eraseFromParent();

  IRBuilder<> TB(TrapBB);
  CallInst *CI = TB.CreateCall(TrapFn);
  CI->setTailCall(false);
  TB.CreateBr(ContBB);
}

struct DetBranchPass : public PassInfoMixin<DetBranchPass> {
  PreservedAnalyses run(Module &M, ModuleAnalysisManager &MAM) {
    LLVMContext &Ctx = M.getContext();
    Type *I64Ty = Type::getInt64Ty(Ctx);
    Type *VoidTy = Type::getVoidTy(Ctx);

    GlobalVariable *BudgetGV = M.getGlobalVariable("__det_budget");
    if (!BudgetGV) {
      BudgetGV = new GlobalVariable(
          M, I64Ty, /*isConstant=*/false, GlobalValue::ExternalLinkage,
          /*Initializer=*/nullptr, "__det_budget");
      BudgetGV->setAlignment(Align(8));
    }

    FunctionType *TrapFTy = FunctionType::get(VoidTy, /*isVarArg=*/false);
    FunctionCallee TrapFn = M.getOrInsertFunction("__det_quantum_trap", TrapFTy);
    if (auto *F = dyn_cast<Function>(TrapFn.getCallee())) {
      F->addFnAttr(Attribute::Cold);
      F->addFnAttr(Attribute::NoInline);
    }

    MDBuilder MDB(Ctx);
    MDNode *UnlikelyWeights = MDB.createBranchWeights(1, 100000);

    bool Changed = false;
    uint64_t TotalSites = 0;

    for (Function &F : M) {
      if (shouldSkipFunction(F))
        continue;

      DominatorTree DT(F);
      SmallPtrSet<BasicBlock *, 16> Targets;
      SmallVector<BasicBlock *, 16> OrderedTargets;

      auto addTarget = [&](BasicBlock *BB) {
        if (Targets.insert(BB).second)
          OrderedTargets.push_back(BB);
      };

      // 1. Function entry block (bounds recursion & call-heavy code).
      addTarget(&F.getEntryBlock());

      // 2. Every loop header targeted by a backedge (DT.dominates(Succ, BB)).
      for (BasicBlock &BB : F) {
        const Instruction *Term = BB.getTerminator();
        if (!Term)
          continue;
        for (const BasicBlock *SuccConst : successors(Term)) {
          BasicBlock *Succ = const_cast<BasicBlock *>(SuccConst);
          if (DT.dominates(Succ, &BB)) {
            addTarget(Succ);
          }
        }
      }

      for (BasicBlock *BB : OrderedTargets) {
        instrumentBlock(BB, BudgetGV, TrapFn, UnlikelyWeights);
        TotalSites++;
        Changed = true;
      }
    }

    if (const char *Verbose = std::getenv("DET_PASS_VERBOSE")) {
      if (Verbose[0] != '\0' && Verbose[0] != '0') {
        errs() << "[det_branch_pass] module " << M.getName() << ": instrumented "
               << TotalSites << " sites\n";
      }
    }

    return Changed ? PreservedAnalyses::none() : PreservedAnalyses::all();
  }
};

} // namespace

extern "C" LLVM_ATTRIBUTE_WEAK ::llvm::PassPluginLibraryInfo
llvmGetPassPluginInfo() {
  return {
      LLVM_PLUGIN_API_VERSION,
      "DetBranchPass",
      "0.1",
      [](PassBuilder &PB) {
        PB.registerOptimizerLastEPCallback(
            [](ModulePassManager &MPM, OptimizationLevel, ThinOrFullLTOPhase) {
              MPM.addPass(DetBranchPass());
            });
        PB.registerPipelineParsingCallback(
            [](StringRef Name, ModulePassManager &MPM,
               ArrayRef<PassBuilder::PipelineElement>) {
              if (Name == "det-branch-counter") {
                MPM.addPass(DetBranchPass());
                return true;
              }
              return false;
            });
      },
  };
}
