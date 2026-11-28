package pt.ulisboa.tecnico.cnv.javassist.tools;

import java.util.List;
import java.util.concurrent.ConcurrentHashMap;

import javassist.CannotCompileException;
import javassist.CtBehavior;

public class ICount extends CodeDumper {

    private static final ConcurrentHashMap<Long, Long> nblocks  = new ConcurrentHashMap<>();
    private static final ConcurrentHashMap<Long, Long> nmethods = new ConcurrentHashMap<>();
    private static final ConcurrentHashMap<Long, Long> ninsts   = new ConcurrentHashMap<>();

    public ICount(List<String> packageNameList, String writeDestination) {
        super(packageNameList, writeDestination);
    }

    private static long tid() { return Thread.currentThread().getId(); }

    /** Reset per-thread counters at the start of each request. */
    public static void startRequest() {
        long tid = tid();
        nblocks.put(tid, 0L);
        nmethods.put(tid, 0L);
        ninsts.put(tid, 0L);
    }

    public static long getInstructionCount() {
        return ninsts.getOrDefault(tid(), 0L);
    }

    public static long getBasicBlockCount() {
        return nblocks.getOrDefault(tid(), 0L);
    }

    public static long getMethodCount() {
        return nmethods.getOrDefault(tid(), 0L);
    }

    public static void incBasicBlock(int position, int length) {
        long tid = tid();
        nblocks.merge(tid, 1L, Long::sum);
        ninsts.merge(tid, (long) length, Long::sum);
    }

    public static void incBehavior(String name) {
        nmethods.merge(tid(), 1L, Long::sum);
    }

    public static void printStatistics() {
        long tid = tid();
        System.out.println(String.format("[%s] Thread %d - methods=%d, blocks=%d, instructions=%d",
            ICount.class.getSimpleName(), tid,
            nmethods.getOrDefault(tid, 0L), nblocks.getOrDefault(tid, 0L), ninsts.getOrDefault(tid, 0L)));
    }

    @Override
    protected void transform(CtBehavior behavior) throws Exception {
        super.transform(behavior);
        behavior.insertAfter(String.format("%s.incBehavior(\"%s\");", ICount.class.getName(), behavior.getLongName()));

        if (behavior.getName().equals("main")) {
            behavior.insertAfter(String.format("%s.printStatistics();", ICount.class.getName()));
        }
    }

    @Override
    protected void transform(BasicBlock block) throws CannotCompileException {
        super.transform(block);
        block.behavior.insertAt(block.line, String.format("%s.incBasicBlock(%s, %s);", ICount.class.getName(), block.getPosition(), block.getLength()));
    }

}
