# Local hardware providers

With the macOS 27 SDK and runtime, Scriptable MacVM can expose custom Virtio PCI functions in a guest. Add a Hardware.json array to a stopped VM bundle. Omit the file for the normal configuration. Restart the guest to change the device layout. Apple Virtualization does not support live snapshots of this configuration.

```json
[
  {"deviceID":176,"pciClassID":18,"pciSubclassID":0,"socket":"example-0","configuration":[79,78,80,85,1,0,0,0]}
]
```

Each of up to 16 entries specifies a single-queue device with up to 256 configuration bytes. Device IDs 176 through 191 map to the [experimental lab PCI IDs](https://www.qemu.org/docs/master/specs/pci-ids.html) 1af4:10f0 through 1af4:10ff. These shared test IDs require a device-specific signature check in the driver. Obtain assigned IDs before distribution. The class and subclass are decimal bytes. Use unique socket names of 1–32 ASCII letters, digits, underscores or hyphens.

## Provider contract

The provider listens at `~/Library/Caches/ScriptableMacVM/Hardware/<socket>.sock` on macOS with a private directory and restrictive permissions. The app connects on demand. No provider code, socket or network service is required in the guest. The guest driver submits ordinary Virtio descriptor chains.

For each chain MacVM sends two little-endian 32-bit unsigned integers (readable length, writable capacity), followed by the readable bytes in descriptor order. The provider replies with one little-endian 32-bit byte count followed by exactly those bytes. The count cannot exceed the writable capacity. Both directions are bounded to 1 MiB. Treat all guest input as untrusted. Provider state belongs to the provider process.

Requests are serialized per device. Socket reads and writes have a 60-second inactivity timeout. On error the chain is returned without a payload and the connection closes. A later submission reconnects. A device reset or stop disconnects its provider. No request is retried implicitly.

## Integration test

Start a visible Linux VM with the example manifest. Check that `lspci -Dnn -d 1af4:10f0` lists a processing accelerator even before starting the provider. Run a matching driver, submit a deliberately invalid request and verify a valid completion afterwards. Repeat on each slot and verify the corresponding host provider receives the work. Test invalid configurations using a duplicate socket, an overlong configuration or an ID outside the experimental range.
