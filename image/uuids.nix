# Fixed filesystem identifiers for the installer image. The GRUB menuentry,
# the fileSystems and the os_list entry all read from here, so a rebuilt
# image mounts the same partitions the installer created.
{
  rootUuid = "a19e2784-eb45-4810-9e2b-480e5cc9d079";
  bootUuid = "8f7cef4d-d20c-4eae-adc7-456619632b8c";

  # The FAT volume id the installer stamps onto the EFI partition.
  espVolumeId = "0x1f5c5309";
}
