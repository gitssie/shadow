"""Check production external page projection and query-key boundaries without a device."""
from pathlib import Path
import subprocess
import tempfile
ROOT = Path(__file__).resolve().parents[1]
source = (ROOT / "src/ShadowCleaner/StateBackend.inc").read_text()
page = source[source.index("static NSDictionary *StateExternalPage("):source.index("static NSArray<NSString *> *StateActionKeys(")]
harness = r'''#import <Foundation/Foundation.h>
#import "SHDWAppStateCatalogQuery.h"
#include <assert.h>
__PRODUCTION__
int main(){@autoreleasepool{
NSString *identifier=@"11111111-2222-4333-8444-555555555555";
NSDictionary *row=@{@"bundleID":@"fixture.app",@"idfv":identifier,@"Fingerprint_Data":[NSData data],@"Fingerprint_Config":@{@"Localization":@{@"Region":@"FR"}},@"businessStatus":@"ordered",@"businessNote":@"sale",@"orderedAt":@1};
NSDictionary *p=StateExternalPage(@{@"items":@[row],@"currentIDFV":identifier,@"currentSnapshot":row,@"recoverySnapshot":row,@"total":@9,@"nextOffset":@4,@"hasMore":@YES,@"restorePending":@YES},@"fixture.app");
assert(!p[@"backups"][0][@"Fingerprint_Data"]&&!p[@"current_snapshot"][@"Fingerprint_Data"]&&!p[@"recovery_snapshot"][@"Fingerprint_Data"]);
assert([p[@"backups"][0][@"businessStatus"]isEqual:@"ordered"]&&p[@"backups"][0][@"Fingerprint_Config"]);
assert([p[@"total"]isEqual:@9]&&[p[@"next_offset"]isEqual:@4]&&[p[@"has_more"]boolValue]&&[p[@"restore_pending"]boolValue]);
NSDictionary *empty=StateExternalPage(@{@"currentIDFV":identifier},@"fixture.app");assert([empty[@"total"]isEqual:@0]&&[empty[@"backups"]count]==0&&[empty[@"current_idfv"]isEqual:identifier]);
assert([StateExternalKeys(@"externalQueryCatalog")containsObject:@"businessStatus"]&&![StateExternalKeys(@"externalQueryCatalog")containsObject:@"refresh"]);
assert(([StateExternalKeys(@"externalBackupDetail")isEqual:@[@"idfv"]]));
puts("external catalog: independent context, BLOB omission, business metadata, empty storage and query boundaries passed");
}return 0;}
'''
with tempfile.TemporaryDirectory(prefix="shadow-external-catalog-") as directory:
    temp=Path(directory)
    main=temp/"main.m"
    main.write_text(harness.replace("__PRODUCTION__",page))
    binary=temp/"test"
    subprocess.run(["xcrun","clang","-fobjc-arc","-Wall","-Wextra","-Werror","-I"+str(ROOT/"sdk/AppState"),str(main),"-framework","Foundation","-o",str(binary)],check=True)
    subprocess.run([str(binary)],check=True)
