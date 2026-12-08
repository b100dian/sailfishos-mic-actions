#!/bin/bash
set -e
set -o pipefail

# Creates an image under mic/sfe-$DEVICE-$RELEASE$EXTRA_NAME
# after downloading the kickstart file from the testing or devel repo.
# Files to be published are collected under mic/upload.
#
# Device configuration is taken from the environment:
#   VENDOR, DEVICE, PORT_ARCH         required
#   FAMILY                            OBS project name, defaults to DEVICE
#   DEVICE_PRETTY                     e.g. "Xperia 5 IV", names the published file
#                                     sailfishos-Xperia-5-IV-$DEVICE-$RELEASE-$VERSION$EXTRA_NAME.zip
#   TESTING_REPO_LAYOUT               versioned (default) or legacy
#   PACK_FORMAT                       gz (default), bz2 or none:
#                                     gz   - mic packs rootfs as .tar.gz, kickstart .bz2 references made .gz
#                                     bz2  - mic packs rootfs as .tar.bz2, kickstart used as is
#                                     none - no mic packing, mic output is published as .tar.bz2 with .md5

VERSION=testing
RELEASE=""

while :; do
    case $1 in
	--release)
	    RELEASE=$2
	    shift
	    ;;

	--version)
	    VERSION=$2
	    shift
	    ;;

	*)
	    break
    esac
    shift
done

[ -z "$VENDOR" ] && (echo "Vendor has to be specified with VENDOR= env" && exit -1)
[ -z "$DEVICE" ] && (echo "Device has to be specified with DEVICE= env" && exit -1)
[ -z "$PORT_ARCH" ] && (echo "Port architecture has to be specified with PORT_ARCH= env" && exit -1)
[ -z "$RELEASE" ] && (echo "Release has to be specified with --release option" && exit -1)

DEVICE_OR_FAMILY=${FAMILY:-$DEVICE}
RELMAJORMINOR=${RELEASE%.*.*}
TESTING_REPO_LAYOUT=${TESTING_REPO_LAYOUT:-versioned}
PACK_FORMAT=${PACK_FORMAT:-gz}
REPO=https://repo.sailfishos.org/obs

SUDO=""
if [ "$(id -u)" -ne 0 ]; then
    SUDO=sudo
fi

case $VERSION in
    testing)
		case $TESTING_REPO_LAYOUT in
		    versioned)
			URL=$REPO/nemo:/testing:/hw:/$VENDOR:/$DEVICE_OR_FAMILY:/${RELMAJORMINOR}/sailfishos_${RELMAJORMINOR}_$PORT_ARCH
			;;
		    legacy)
			URL=$REPO/nemo:/testing:/hw:/$VENDOR:/$DEVICE_OR_FAMILY/sailfishos_${RELMAJORMINOR}
			;;
		    *)
			echo "Testing repo layout (versioned or legacy) is not valid: TESTING_REPO_LAYOUT=$TESTING_REPO_LAYOUT"
			exit -2
			;;
		esac
		;;
    devel)
		URL=$REPO/nemo:/devel:/hw:/$VENDOR:/$DEVICE_OR_FAMILY/sailfish_latest_$PORT_ARCH
		;;
    *)
	echo "Version (devel or testing) is not valid, specify it using --version option: VERSION=$VERSION"
    	exit -2
		;;
esac

case $PACK_FORMAT in
    gz)
		PACK_TO=--pack-to=sfe-$DEVICE-$RELEASE$EXTRA_NAME.tar.gz
		;;
    bz2)
		PACK_TO=--pack-to=sfe-$DEVICE-$RELEASE$EXTRA_NAME.tar.bz2
		;;
    none)
		PACK_TO=""
		;;
    *)
	echo "Pack format (gz, bz2 or none) is not valid: PACK_FORMAT=$PACK_FORMAT"
	exit -2
		;;
esac

TMPWORKDIR=/tmp/create-image
mkdir -p $TMPWORKDIR

OUTPUTDIR=$(pwd)/mic
mkdir -p $OUTPUTDIR

echo "Downloading from $URL/repodata/repomd.xml"
# Removing the xmlns from the xml as default namespace is almost unusable.
curl -fL "$URL/repodata/repomd.xml" --output - | sed -e 's/xmlns=".*"//g' > $TMPWORKDIR/repomd.xml
PRIMARY=$(xmllint --xpath "string(/repomd/data[@type='primary']/location/@href)" $TMPWORKDIR/repomd.xml)

echo "Downloading from $URL/$PRIMARY"
curl -fL "$URL/$PRIMARY" --output - | gunzip > $TMPWORKDIR/primary.xml
# Got away without referencing elements from default namespace, attributes work.
KICKSTART=$(xmllint --xpath "string(//*[contains(@href, 'droid-config-$DEVICE-ssu-kickstarts')]/@href)" $TMPWORKDIR/primary.xml)
[ -z "$KICKSTART" ] && (echo "Package droid-config-$DEVICE-ssu-kickstarts not found in $URL" && exit -3)

echo "Downloading from $URL/$KICKSTART"
rm -rf $TMPWORKDIR/rpm/
curl -fL "$URL/$KICKSTART" --output - | rpm2cpio - | cpio -idmv -D $TMPWORKDIR/rpm/

KS=$TMPWORKDIR/rpm/usr/share/kickstarts/Jolla-\@RELEASE\@-$DEVICE-\@ARCH\@.ks
# mic names the .packages/.files after the kickstart file, replacing only the tokens
# used inside it. Newer droid-configs %pack copies Jolla-$VERSION_ID@EXTRA_NAME@-$DEVICE-@ARCH@.*
if grep -q "@EXTRA_NAME@" $KS; then
    MICKS=$OUTPUTDIR/Jolla-\@RELEASE\@\@EXTRA_NAME\@-$DEVICE-\@ARCH\@.ks
else
    MICKS=$OUTPUTDIR/Jolla-\@RELEASE\@-$DEVICE-\@ARCH\@.ks
fi

if [ "$PACK_FORMAT" == "gz" ]; then
    # make gz not bz2
    sed -e "s/\.bz2/\.gz/g" $KS > $MICKS
else
    cp $KS $MICKS
fi


echo "Creating mic with $MICKS "
$SUDO mic create fs $PACK_TO --arch=$PORT_ARCH \
 --tokenmap=ARCH:$PORT_ARCH,RELEASE:$RELEASE,EXTRA_NAME:$EXTRA_NAME,DEVICEMODEL:$DEVICE,RELEASEMAJORMINOR:$RELMAJORMINOR \
 --record-pkgs=name,url --outdir=$OUTPUTDIR/sfe-$DEVICE-$RELEASE$EXTRA_NAME \
 $MICKS

MICDIR=$OUTPUTDIR/sfe-$DEVICE-$RELEASE$EXTRA_NAME
UPLOADDIR=$OUTPUTDIR/upload
mkdir -p $UPLOADDIR

if [ -n "$DEVICE_PRETTY" ]; then
    UPLOAD_NAME=sailfishos-${DEVICE_PRETTY// /-}-${DEVICE^^}-$RELEASE-$VERSION$EXTRA_NAME
else
    UPLOAD_NAME=sailfishos-$DEVICE-$RELEASE-$VERSION$EXTRA_NAME
fi

if [ "$PACK_FORMAT" == "none" ]; then
    ARTIFACT=$UPLOADDIR/$UPLOAD_NAME.tar.bz2
    echo "Packing $MICDIR to $ARTIFACT"
    $SUDO tar -cjSf $ARTIFACT -C $MICDIR .
    md5sum $ARTIFACT | awk '{print $1}' > $ARTIFACT.md5
else
    ZIP=$(ls $MICDIR/*.zip)
    # Without a pretty name, the zip keeps the name given by the kickstart
    if [ -n "$DEVICE_PRETTY" ]; then
        ARTIFACT=$UPLOADDIR/$UPLOAD_NAME.zip
    else
        ARTIFACT=$UPLOADDIR/$(basename $ZIP)
    fi
    echo "Linking $ZIP to $ARTIFACT"
    $SUDO ln -f $ZIP $ARTIFACT
fi
