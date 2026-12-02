@class NSString;
extern void consume(NSString *,const char *);
extern void NSLog(NSString *,...);
static NSString *const AMGlobal=@"global-stays";
void AMExample(void) {
    NSString *text=@"safe-object";
    const char *key="safe-c-string";
    static NSString *saved=@"static-stays";
    char buffer[]="array-stays";
    unsigned long size=sizeof("sizeof-stays");
    if(text==@"identity-stays")consume(text,key);
    NSLog(@"format-stays %@",text);
    consume(@"another-safe","another-c");
    consume(saved,buffer);
    (void)size;(void)AMGlobal;
}
@interface AMFixture
- (NSString *)label;
@end
@implementation AMFixture
- (NSString *)label { return @"method-safe"; }
@end
