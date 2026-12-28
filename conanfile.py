from conan import ConanFile
from conan.tools.microsoft import is_msvc

from os import getenv
from pathlib import Path

required_conan_version = ">=2.35.0"

class VCMI(ConanFile):
    settings = "os", "compiler", "build_type", "arch"

    _libRequires = [
        "minizip/[^1.2.12]",
        "zlib/[^1.2.12]",
        "libiconv/1.17",
    ]
    _clientRequires = [
        "libsquish/[^1.15]",
        "onetbb/[^2021.7]",
        "sdl_image/[^3.4.4]",
        "sdl_mixer/[^3.2.0]",
        "sdl_ttf/[^3.2.2]",
    ]
    _launcherRequires = [
        "xz_utils/[^5.2.5]", # innoextract
    ]
    requires = _libRequires + _clientRequires + _launcherRequires

    options = {
        "target_pre_windows10": [True, False],
        "with_ffmpeg": [True, False],
        "with_onnxruntime": [True, False],
        "with_discord_presence": [True, False],
        "lua_lib": ["luajit", "lua"],
        "qt_version": ["None", 5, 6],
    }
    default_options = {
        "target_pre_windows10": False,
        "with_ffmpeg": True,
        "with_onnxruntime": True,
        "with_discord_presence": True,
        "lua_lib": "luajit",
        "qt_version": 5,
    }

    def config_options(self):
        isMobile = self.settings.os == "iOS" or self.settings.os == "Android"

        # shared options should be synced with conan_profiles/base/common (and possibly others)
        self.options["boost"].shared = True
        self.options["bzip2"].shared = True
        self.options["libiconv"].shared = True
        self.options["libpng"].shared = True
        self.options["minizip"].shared = True
        self.options["ogg"].shared = True
        self.options["opus"].shared = True
        self.options["qt"].shared = self.settings.os != "iOS"
        self.options["xz_utils"].shared = True
        self.options["zlib"].shared = True

        # static on "single app" platforms
        isSdlShared = not isMobile
        self.options["sdl"].shared = isSdlShared
        self.options["sdl_image"].shared = isSdlShared
        self.options["sdl_mixer"].shared = isSdlShared
        self.options["sdl_ttf"].shared = isSdlShared

        self.options["qt"].openssl = False
        self.options["qt"].qtsvg = True
        if self.settings.os == "Android" and self.options.qt_version != "None":
            self.options["qt"].android_sdk = getenv("ANDROID_HOME")
        if isMobile:
            self.options["qt"].opengl = "es2"

        if self.settings.os == "Windows":
            self.options.qt_version = 6
        else:
            del self.options.target_pre_windows10

        if isMobile:
            del self.options.with_discord_presence

    # hard requirements on dependencies' options
    def configure(self):
        if self.options.qt_version != "None":
            self.options["qt"].qttools = True
            self.options["qt"].with_md4c = True
        if self.settings.os == "Android" and self.options.qt_version == 5:
            self.options["qt"].qtandroidextras = True

        if self.options.lua_lib == "lua":
            self.options["lua"].compile_as_cpp = True

        if is_msvc(self):
            # required because VCMI uses dynamic runtime
            self.options["boost"].shared = True
            self.options["ffmpeg"].shared = True

    def requirements(self):
        # onnxruntime depends on exact boost version
        # placing it before our boost requirement ensures that this version will be in the graph to prevent conflicts like:
        # Conflict between boost/1.83.0 and boost/1.90.0 in the graph.
        # see https://docs.conan.io/2/knowledge/faq.html#getting-version-conflicts-even-when-using-version-ranges
        if self.options.with_onnxruntime:
            self.requires("onnxruntime/1.18.1")

        # lib
        # boost::filesystem removed support for Windows < 10 in v1.87
        boostMinVersion = "1.74"
        if self.options.get_safe("target_pre_windows10", False):
            self.requires(f"boost/[>={boostMinVersion} <1.87]")
        else:
            self.requires(f"boost/[^{boostMinVersion}]")

        if self.options.lua_lib == "luajit":
            luajitVersionFile = Path(__spec__.origin).resolve().parent / "luajit_version"
            luajitVersion = luajitVersionFile.read_text().rstrip()
            self.requires(f"luajit/{luajitVersion}", git="kambala-decapitator/conan-luajit")
        else:
            self.requires("lua/[^5.4.7]")

        # client
        if self.options.with_ffmpeg:
            self.requires("opus/[<1.6]") # 1.6 doesn't build for Windows ARM: https://github.com/xiph/opus/pull/478
            self.requires("ffmpeg/[>=4.4]")

        if self.options.get_safe("with_discord_presence", False):
            self.requires("fmt/[>=12.1.0]")
            self.requires("glaze/[>=5.5.4]")

        # sdl_mixer requires SDL 3.4+
        if self.settings.os == "Linux":
            # TODO: remove once https://github.com/conan-io/conan-center-index/issues/31693 is fixed
            # this is rrev before https://github.com/conan-io/conan-center-index/pull/30794 merge
            self.requires("sdl/3.4.16#fe421775c8e1866eb22a3ba23ef8fd62")
        else:
            self.requires("sdl/[^3.4.0]")

        # launcher
        if self.options.qt_version == 5:
            self.requires("qt/5.15.19")
        elif self.options.qt_version == 6:
            if self.settings.os == "Windows":
                self.requires("qt/6.12.1")
            elif self.settings.os == "Android":
                self.requires("qt/[^6.12.1]")
            else:
                self.requires("qt/[^6.8]")

        # macOS SDK has libcurl, nothing else depends on it
        if self.settings.os != "Macos":
            self.requires("libcurl/[^8.17]") # 8.17 added Apple SecTrust support
