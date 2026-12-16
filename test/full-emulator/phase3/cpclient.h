/* EMULATOR ONLY. Declarations for the radio's own /opt/lib/libCarPlayClient.so (software 5614,
 * "CP_INTERFACE_2.0_1.0_210.81_R6", API1.9_PLATFORM1.7), as the test client cpclient.c calls it.
 * No code from the radio is included here: only the structures a caller passes and what the fields mean.
 * Behaviour notes: docs/design/phase3-device-plugin.md, section 11.
 *
 * Transport: libCarPlayClient talks to carplayd over TCP 127.0.0.1:3722 (IPCClientCreate/Start
 * from libAirPlaySupport.so, called inside CarPlayCreate). Requests are binary plists, opcodes:
 * 10001 Create, 10002 Start, 10003 Stop, 10008 Destroy. carplayd -> client callbacks are opcodes
 * 20000..20012; each is run on a private dispatch queue ("ClientCallback") inside the library, so
 * no main loop / CFRunLoop is needed in the caller (carplay_App imports none).
 */
#ifndef CPCLIENT_H
#define CPCLIENT_H
#include <stdint.h>
#include <stddef.h>

/* ---- accessory info: CarPlayInfoInit fills in defaults; CarPlayCreate turns each field into a key of
 *      the "accInfo" dictionary. ---- */
typedef struct {
    const void   *platform;          /* -> accPlatform (data), with platformLen. carplay_App: "AirPlayVirtualTouchScreen" */
    uint32_t      platformLen;       /* carplay_App: 25 */
    const char   *configFile;        /* -> accConfigFile (string, skipped if NULL/"") */
    const uint8_t *btAddrs;          /* n * 6 bytes -> accBluetooth (array of 6-byte data) */
    uint32_t      btCount;
    const char   *name;              /* -> accName          (default "CarPlay") */
    const char   *model;             /* -> accModel         (default "CarPlayAccessory") */
    const char   *firmware;          /* -> accFirmware      (default "1.0") */
    const char   *hardware;          /* -> accHardware      (default "1.0") */
    const char   *manufacturer;      /* -> accManufacturer  (default "CarPlayAccessory") */
    const char   *serial;            /* -> accSerial        (default "0123456789") */
    const uint8_t *uniqueId;         /* 6 bytes -> accUniqueId (data, skipped if NULL) */
    const void   *oemIcons;          /* n entries -> accOemIcon array of {accOemIconInfo, accOemIconPath};
                                        carplay_App: one 104x104 icon from /opt/data/carplay/ */
    uint32_t      oemIconCount;
    const char   *oemIconLabel;      /* -> accOemIconLabel  (default "Exit") */
    uint8_t       oemIconEnabled;    /* -> accOemIconEnabled (bool, default 1) */
    uint8_t       _padA[3];
    const char   *osInfo;            /* -> accOSInfo        (default "DefaultOS") */
    uint8_t       rightHandMode;     /* -> accRightHandMode (bool) */
    uint8_t       _padB[3];
    const char   *interfaceName;     /* -> accNetworkInterface (skipped if NULL/""). carplayd hands it to
                                        CarPlayDeviceCreate (plug-in ifname, NULL -> "usb0") and to the
                                        AirPlay server as "interfaceName". carplay_App sends NULL. */
    const char   *settingsIconPath;  /* -> accSettingsIcon */
    const void   *screenParams;      /* 16 bytes -> accScreenParams; see cp_screen_params_t */
    uint8_t       limitedUI;         /* -> accLimitedUI (bool) */
    uint8_t       _padC[3];
    int32_t       limitedUIElements; /* -> accLimitedUIElements (number) */
    const char  **hidLanguages;      /* -> accHIDLanguages (array of strings) */
    uint8_t       hidLanguageCount;
    uint8_t       _padD[3];
    int32_t       inputMask;         /* -> accInputMask (number; default 0x12, carplay_App 0x3a) */
    const void   *touchInfo;         /* 16 bytes -> accTouchInfo */
    const void   *knobInfo;          /*  8 bytes -> accKnobInfo */
    const void   *playKeysInfo;      /* 12 bytes -> accPlayKeysInfo */
    const void   *telKeysInfo;       /* 12 bytes -> accTelKeysInfo */
    const void   *touchpadInfo;      /* 24 bytes -> accTouchpadInfo */
    const void   *hidGeneric;        /* n entries -> accHIDGenericInfoArray (accHIDGenericInfo, accHIDGenericName,
                                        accHIDGenericDesc) */
    uint32_t      hidGenericCount;
} cp_info_t;

/* 16-byte screen block. carplay_App: {480, 800, 85, 142, 60, 0, 1}; library default {480, 800, 150, 200, 60, 0, 0}.
   Field names are guesses from carplayd keys (widthPixels, widthPhysical, maxFPS, primaryInputDevice). */
typedef struct { uint16_t heightPixels, widthPixels, heightMM, widthMM, maxFPS, pad; uint32_t primaryInput; } cp_screen_params_t;

/* ---- delegate: copied into the client proxy. CarPlayCreate sends one "slot present" flag per callback
 *      (accDelegateInfo, with the client id); carplayd only installs a forwarder for slots whose flag is set.
 *      The library checks each slot for NULL before calling.
 *      Note: the library only ever sets those flags, never clears them,
 *      so for NULL slots the stock client sends whatever happened to be in that memory. ---- */
typedef struct {
    void *context;                                                                       /* first arg of every callback */
    void (*deviceStatusChanged)(void *ctx, int status, const char *serial);             /* op 20001, keys accStatus, accSerialNum (serial may be NULL). carplay_App: NULL */
    void (*iap2Session)(void *ctx, uint32_t iap2Handle);                                 /* op 20002, key iap2handle */
    void (*setInputMode)(void *ctx, const void *mode12);                                 /* op 20003, accHIDInputMode, 12 bytes. carplay_App: NULL */
    void (*disableBluetooth)(void *ctx, const uint8_t addr[6]);                          /* op 20004, accBluetoothAddress */
    int  (*resourceRequest)(void *ctx, int resource, int requestType);                   /* op 20005, accResource, accResourceRequestType;
                                                                                            the return value goes back unchanged
                                                                                            and carplayd waits for it. resource 1 = screen,
                                                                                            2 = audio. Meaning in carplayd:
                                                                                            1 = grant now; anything else = not now.
                                                                                            Screen (requestType -1, sent when the phone's
                                                                                            modesChanged asks for the screen while the accessory holds
                                                                                            it): "not now" leaves the request pending until
                                                                                            CarPlayAvailableResource(h, 1).
                                                                                            Audio (requestType = audio type 1..8 from the
                                                                                            stream's audioType, 1 = default): "not now" fails the audio
                                                                                            request (-6721) but also leaves it pending.
                                                                                            carplay_App: screen -> posts a state-machine event to
                                                                                            ask the HMI and returns 0, then calls
                                                                                            CarPlayAvailableResource(VIDEO) on CMD_CPS_HMI_SUCCESS;
                                                                                            audio -> waits for the HMI to release audio, returns 1. */
    void (*resourceChanged)(void *ctx, int screenEntity, int audioEntity);               /* op 20006, accScreenEntity, accAudioEntity */
    void (*appStateChanged)(void *ctx, int appState, int entity, int speechMode);        /* op 20007, appState, accEntity, accSpeechMode */
    void (*nativeUILaunch)(void *ctx);                                                   /* op 20008 */
    void (*duckAudio)(void *ctx, int durationMs, int volumedB);                          /* op 20010, inDurationMsec, inVolumedB (low 32 bits of int64) */
    void (*unduckAudio)(void *ctx, int durationMs);                                      /* op 20011, inDurationMsec */
    void (*notification)(void *ctx, int notify, int p1, int p2, int p3);                 /* op 20009, accNotify, accNotifyParam1..3 */
    void (*getPlatformInfo)(void *ctx, int resource, void *data, uint32_t len);          /* op 20012, accResource, accPlatformInfo (data,
                                                                                            in/out: the same buffer is sent back as the reply) */
} cp_delegate_t;

/* ---- CarPlayStart parameters. If the pointer is NULL, no "accInfo" is sent. ---- */
typedef struct { int32_t a, b, c; } cp_transfer_info_t;   /* {priority, take constraint, borrow constraint}, as cp_constraints_t */
typedef struct {
    int32_t  nightMode;            /* -> accNightMode (number) */
    uint8_t  phoneAppState;        /* -> phoneAppState (bool) */
    uint8_t  turnByTurnAppState;   /* -> turnbyturnAppState (bool) */
    uint8_t  _pad[2];
    int32_t  speechMode;           /* -> accSpeechMode */
    int32_t  mainAudioTransfer;    /* -> accAudioTransfer; carplay_App: 1 (take) normally, 3 (borrow) while muted/standby */
    const cp_transfer_info_t *audioTransferInfo;  /* -> accAudioTransferInfo (only if mainAudioTransfer != 0); carplay_App {1,1,1} */
    int32_t  screenTransfer;       /* -> accScreenTransfer; carplay_App 1 normally, 3 in reversing camera/standby */
    const cp_transfer_info_t *screenTransferInfo; /* -> accScreenTransferInfo (only if screenTransfer != 0); carplay_App {1,1,1} */
} cp_start_t;

/* Completion of CarPlayStart (op 20000): carplayd sends back userData, the status and the callback;
   the library calls callback(userData, status, blob). carplay_App: status 0 = OK,
   else "Start carplay failed with error = %d". */
typedef void (*cp_start_done_t)(void *userData, int status, const void *blob24);

/* handle: opaque, allocated by the library. *handle must be NULL before Create (else -100). */
typedef void *cp_handle_t;

const char *CarPlayGetVersion(void);                            /* returns the library's revision string ("$Revision: CP_INTERFACE_... $") */
int CarPlayInfoInit(cp_info_t *info);                           /* 0 ok, -3 if NULL */
int CarPlayCreate(cp_handle_t *handleOut, const cp_info_t *info, const cp_delegate_t *delegate);
                                                                /* connects to 127.0.0.1:3722, sends op 10001 and waits for the reply.
                                                                   0 ok; -3 NULL arg; -100 *handleOut not NULL; -4 no memory;
                                                                   -1 if IPCClientCreate/Start fails (carplayd not listening; seen
                                                                   under qemu-user: "[CPIPCClient] status: -1") or the send fails;
                                                                   otherwise the server's reply status. info may be NULL (empty accInfo). */
int CarPlayStart(cp_handle_t handle, const cp_start_t *start, cp_start_done_t done, void *userData);
                                                                /* op 10002, sync reply; returns AccRetStatus from carplayd (0 ok), -1 on
                                                                   IPC error, -2 if handle NULL. done/userData go to carplayd as
                                                                   accCallback/accUserData (int64); if done is NULL carplayd takes its
                                                                   other branch (synchronous start without completion). */
int CarPlayStop(cp_handle_t handle);                            /* op 10003 */
int CarPlayDestroy(cp_handle_t handle);                         /* op 10008; frees handle on success */

/* ---- resources (step 3b). Resource 1 = screen, 2 = main audio. Transfer types (carplayd log strings):
 *      0 None, 1 Take, 2 Untake, 3 Borrow, 4 Unborrow.
 *      All three return -103 while no AirPlay session runs (a carplayd flag set at session start,
 *      cleared at its end), -2 for a bad handle, -3 for bad arguments. ---- */
typedef struct {
    int32_t priority;          /* 1 NiceToHave, 2 User */
    int32_t takeConstraint;    /* 1 Anytime, 2 User, 3 Never; must be 0 (Invalid) for Borrow */
    int32_t borrowConstraint;  /* Take: borrow constraint, Borrow: unborrow constraint; 1 Anytime, 2 User, 3 Never */
} cp_constraints_t;            /* -> accResourceChange. carplay_App "TAKE,USER,USER,ANYTIME" = {2,2,1},
                                  "BORROW,USER,INVALID,NEVER" = {2,0,3}. These are also the three ints of
                                  cp_transfer_info_t in CarPlayStart. */

/* The ACCESSORY takes (1) or borrows (3) the resource back from the phone: carplayd sends the phone a
   changeModes (AirPlayReceiverSessionChangeModes) and sets the resource state to "accessory".
   op 10054. NULL constraints: carplayd fills in defaults. carplay_App: VIDEO Take {2,2,1}
   on CMD_HMI_EXIT_CARPLAY. */
int CarPlayAcquireResource(cp_handle_t h, int resource, int transferType, const cp_constraints_t *c);
/* The accessory gives the resource back: Untake (2) or Unborrow (4); changeModes to the phone. op 10055.
   carplay_App: VIDEO Unborrow on CMD_CPS_VIDEO_RESOURCE_NOW_AVAIL. */
int CarPlayReleaseResource(cp_handle_t h, int resource, int transferType);
/* Answers a pending resourceRequest (see the delegate's resourceRequest): if the phone's request is still pending,
   carplayd sets the resource state to "CarPlay may use it" (resourceState 0 -> AirPlay session property
   "resourceState" -> AirPlayReceiverSessionSetScreenResourceState(0)).
   Asynchronous in carplayd (dispatch_async); returns 0 when queued. op 10059, 4-byte int body.
   carplay_App: VIDEO on CMD_CPS_HMI_SUCCESS (the HMI now shows the CarPlay page). */
int CarPlayAvailableResource(cp_handle_t h, int resource);
/* op 10005. appType may be NULL (carplay_App passes NULL, NULL, NULL). */
int CarPlayAppLaunch(cp_handle_t h, const char *appType, cp_start_done_t done, void *userData);

#endif
