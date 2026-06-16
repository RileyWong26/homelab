## Setup
1. Setup USB with your desired server os (this home lab uses Ubuntu server, flashed onto the usb using Rufus for a bootable usb)
2. Enable Virtualization Technology in BIOS (allows VMs to be created, skip if not planning to set up any VMs)
3. Correct the date and time in the BIOS



## Troubleshooting

#### Laptop can not find the USB
Fix: Enter BIOS and disable secure boot. Secure boot blocks suspicious USBs from being booted into.

#### Installing the Ubuntu Server, getting stuck installing the setup with disk unable to be found
Fix: Enter BIOS, disable secure boot. Set SATA Controller to AHCI
