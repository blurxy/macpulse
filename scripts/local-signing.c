#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void check(OSStatus status, const char *operation) {
    if (status == errSecSuccess) return;
    fprintf(stderr, "Local signing could not %s (%d). Check the login keychain in Keychain Access.\n",
            operation, (int)status);
    exit(1);
}

static CFDataRef file_data(const char *path) {
    FILE *file = fopen(path, "rb");
    if (!file) return NULL;
    unsigned char bytes[32768];
    size_t length = fread(bytes, 1, sizeof(bytes), file);
    int valid = length > 0 && feof(file) && !ferror(file);
    fclose(file);
    return valid ? CFDataCreate(NULL, bytes, length) : NULL;
}

int main(int argc, char **argv) {
    if (argc < 3 || argc > 5) return 64;
    check(SecKeychainSetUserInteractionAllowed(false), "disable prompts");
    SecKeychainRef keychain = NULL;
    SecKeychainStatus status = 0;
    check(SecKeychainOpen(argv[1], &keychain), "open the login keychain");
    check(SecKeychainGetStatus(keychain, &status), "check the login keychain");
    if (!(status & kSecUnlockStateStatus)) {
        fprintf(stderr, "The login keychain is locked. Unlock it in Keychain Access and rerun.\n");
        return 1;
    }

    if (strcmp(argv[2], "import") == 0 && argc == 5) {
        if (!(status & kSecWritePermStatus)) return 1;
        SecTrustedApplicationRef application = NULL;
        check(SecTrustedApplicationCreateFromPath("/usr/bin/codesign", &application), "identify codesign");
        CFArrayRef applications = CFArrayCreate(NULL, (const void **)&application, 1, &kCFTypeArrayCallBacks);
        SecAccessRef access = NULL;
        check(SecAccessCreate(CFSTR("MacPulse Local Signing"), applications, &access), "prepare codesign access");
        CFDataRef data = file_data(argv[3]);
        CFDataRef password = file_data(argv[4]);
        if (!data || !password) return 1;
        CFStringRef passphrase = CFStringCreateWithBytes(NULL, CFDataGetBytePtr(password), CFDataGetLength(password),
                                                         kCFStringEncodingASCII, false);
        if (!passphrase) return 1;
        SecExternalFormat format = kSecFormatPKCS12;
        SecExternalItemType type = kSecItemTypeAggregate;
        SecItemImportExportKeyParameters parameters = {
            .version = SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION,
            .passphrase = passphrase,
            .accessRef = access
        };
        check(SecItemImport(data, NULL, &format, &type, 0, &parameters, keychain, NULL), "import the signing identity");
        return 0;
    }

    if (strcmp(argv[2], "check") != 0 || argc != 4) return 64;
    CFDataRef data = file_data(argv[3]);
    if (!data) return 1;
    SecCertificateRef certificate = SecCertificateCreateWithData(NULL, data);
    if (!certificate) return 1;
    SecIdentityRef identity = NULL;
    check(SecIdentityCreateWithCertificate(keychain, certificate, &identity), "find the signing private key");
    SecKeyRef key = NULL;
    check(SecIdentityCopyPrivateKey(identity, &key), "inspect the signing key");
    SecAccessRef access = NULL;
    check(SecKeychainItemCopyAccess((SecKeychainItemRef)key, &access), "read the signing key access list");
    CFArrayRef acls = SecAccessCopyMatchingACLList(access, kSecACLAuthorizationSign);
    SecTrustedApplicationRef codesign = NULL;
    check(SecTrustedApplicationCreateFromPath("/usr/bin/codesign", &codesign), "identify codesign");
    CFDataRef trusted = NULL;
    check(SecTrustedApplicationCopyData(codesign, &trusted), "read codesign identity");
    for (CFIndex index = 0; acls && index < CFArrayGetCount(acls); index++) {
        CFArrayRef applications = NULL;
        CFStringRef description = NULL;
        SecKeychainPromptSelector prompt;
        check(SecACLCopyContents((SecACLRef)CFArrayGetValueAtIndex(acls, index), &applications,
                                &description, &prompt), "check signing authorization");
        if (!applications || prompt & kSecKeychainPromptRequirePassphase) continue;
        for (CFIndex app = 0; app < CFArrayGetCount(applications); app++) {
            CFDataRef permitted = NULL;
            if (SecTrustedApplicationCopyData((SecTrustedApplicationRef)CFArrayGetValueAtIndex(applications, app),
                                              &permitted) == errSecSuccess && CFEqual(permitted, trusted)) return 0;
        }
    }
    fprintf(stderr, "The MacPulse key may prompt for access. Review its codesign access in Keychain Access.\n");
    return 1;
}
