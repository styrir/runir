#include "TestSupportLoad.h"

// Swift has no supported way to run code when a bundle is loaded. XCTest offers nothing that also
// works when only some tests are run.
__attribute__((constructor)) static void loaded(void) { testBundleDidLoad(); }

void testSupportKeepLoader(void) {}
