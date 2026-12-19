import unittest

from bench_rebuild import crate_type, passes
from sample_areas import areas

# The shape of a macOS `sample` report: a waiting main thread, then the thread rustc compiles on.
REPORT = """Call graph:
    10 Thread_1   DispatchQueue_1: com.apple.main-thread  (serial)
    + 10 start  (in dyld) + 1  [0x1]
    + ! 10 _RNvCs1_15rustc_interface4util4wait  (in librustc_driver.dylib) + 1  [0x1]
    9 Thread_2: rustc
    + 9 thread_start  (in libsystem_pthread.dylib) + 8  [0x1]
    + ! 9 _RNvNtCs1_15rustc_interface6passes28create_and_enter_global_ctxt  (in librustc_driver.dylib) + 1  [0x1]
    + ! : 6 _RNvNtCs1_18rustc_monomorphize32collect_and_partition_mono_items  (in librustc_driver.dylib) + 1  [0x1]
    + ! : | 2 _RNvNtCs1_10zrust_shim14early_metadata13upstream_list  (in libzrust_shim.dylib) + 1  [0x1]
    + ! : | 4 _RNvNtCs1_18rustc_monomorphize9collector  (in librustc_driver.dylib) + 1  [0x1]
    + ! : 3 _RINvCs1_13rustc_fs_util12link_or_copyCs2_10zrust_shim  (in libzrust_shim.dylib) + 1  [0x1]

Total number in stack (recursive counted multiple, when >=5):
"""


class RebuildTools(unittest.TestCase):
    def test_passes_reads_top_level_times(self):
        log = "time:   1.741; rss:  1GB ->  2GB (  +1GB)\ttotal\ntime:   0.648; rss:  1GB ->  1GB (  +0MB)\tcodegen_crate\n"
        self.assertEqual(passes(log), {"total": 1.741, "codegen_crate": 0.648})

    def test_crate_type_follows_its_flag(self):
        self.assertEqual(crate_type("rustc\n--crate-name\nx\n--crate-type\nlib\n--emit=link"), "lib")

    def test_areas_count_the_compiler_thread_and_nested_areas_in_both(self):
        found, total = areas([REPORT, REPORT])
        self.assertEqual(total, 9)
        self.assertEqual(found["item collection and partitioning"], 6)
        self.assertEqual(found["upstream generic lists: open and decode"], 2)
        self.assertEqual(found["reuse_object: link of each unchanged object"], 3)
        self.assertEqual(found["macro expansion"], 0)


if __name__ == "__main__":
    unittest.main()
