# Host options of the shared preview storage (services.pr-previews.storage).
{ lib, ... }:
with lib;
{
  options = {
    enable = mkEnableOption "the shared S3 storage for previews";

    package = mkOption {
      type = types.package;
      description = "SeaweedFS package. The flake of this module sets it.";
    };

    host = mkOption {
      type = types.str;
      example = "storage.preview.example.com";
      description = "Public host name of the storage. A file is at `https://<host>/<bucket>/<key>`.";
    };

    basePort = mkOption {
      type = types.port;
      default = 13500;
      description = "The server listens on 127.0.0.1, on basePort..basePort+3 and basePort+10..basePort+13.";
    };

    softLimit = mkOption {
      type = types.ints.positive;
      default = 5120;
      description = ''
        MiB that all previews together may store. The sweep checks it, so one
        upload can pass it. After that, only a preview that was created with
        `--large-files` accepts uploads.
      '';
    };

    hardLimit = mkOption {
      type = types.ints.positive;
      default = 8192;
      description = ''
        Size in MiB of the image file that holds everything. Uploads always
        stop here. The image takes space on the host only for the files in it.
        A higher value grows the image at the next start; a lower value changes
        nothing.
      '';
    };

    minFreeDisk = mkOption {
      type = types.ints.unsigned;
      default = 3072;
      description = ''
        MiB that must stay free on the disk of the host. Below this, no preview
        can upload, also not one with `--large-files`. The sweep checks it, so a
        fast upload can pass it before the next check.
      '';
    };

    reserve = mkOption {
      type = types.ints.positive;
      default = 256;
      description = ''
        The server refuses uploads when the image has less than this many MiB
        free. It checks about once a minute, so a fast upload can pass it. The
        real limit is the size of the image.
      '';
    };

    volumeSize = mkOption {
      type = types.ints.positive;
      default = 512;
      description = "Size limit in MiB of one SeaweedFS volume file.";
    };

    memoryMax = mkOption {
      type = types.ints.positive;
      default = 1024;
      description = ''
        MiB of memory that the storage server may use. The server tries to stay
        below 75 % of it, so that large uploads do not reach the limit.
      '';
    };

    sweepInterval = mkOption {
      type = types.str;
      default = "1min";
      description = "Time between two checks of the limits, of the files that no preview uses, and of the uploads that nobody finished.";
    };
  };
}
