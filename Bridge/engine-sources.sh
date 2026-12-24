#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 OrcaPad contributors
# Shared engine compile list — the single source of truth consumed by BOTH
# Bridge/build-core.sh (iOS archive) and Bridge/build-host-tests.sh (host
# contract tests). The two builds must never drift apart: the duplicate
# archive-member bug of 2026-10-06 came from lists diverging.
#
# Each record is one line:
#   cxx<TAB>/absolute/path.cpp<TAB>extra flags (space separated, optional)
#   c  <TAB>/absolute/path.c<TAB>extra flags (space separated, optional)
engine_sources() {
    local ROOT SRC DEPS f
    ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    SRC="$ROOT/upstream/orcaslicer/src"
    DEPS="$ROOT/upstream/orcaslicer/deps_src"

    # vendored admesh (mesh read/repair)
    for f in connect normals shared stl_io stlinit util; do
        printf 'cxx\t%s\n' "$DEPS/admesh/$f.cpp"
    done

    # vendored qhull — EXACT file lists from deps_src/qhull/CMakeLists.txt
    # (libqhull_SOURCES). Do not glob, do not "fix": the C/C++ hook split
    # (qh_fprintf vs qh_malloc vs qh_fprintf_rbox ownership) is deliberate.
    for f in global_r stat_r geom2_r poly2_r merge_r libqhull_r geom_r poly_r \
             qset_r mem_r random_r usermem_r io_r user_r rboxlib_r; do
        printf 'c\t%s\n' "$DEPS/qhull/src/libqhull_r/$f.c"
    done
    for f in Coordinates PointCoordinates Qhull QhullFacet QhullFacetList \
             QhullFacetSet QhullHyperplane QhullPoint QhullPointSet QhullPoints \
             QhullQh QhullRidge QhullSet QhullStat QhullVertex QhullVertexSet \
             RboxPoints RoadError RoadLogEvent; do
        printf 'cxx\t%s\n' "$DEPS/qhull/src/libqhullcpp/$f.cpp"
    done

    # libslic3r geometry subset (grows link-error-driven)
    for f in libslic3r.cpp Point.cpp Line.cpp MultiPoint.cpp Polygon.cpp Polyline.cpp \
             BoundingBox.cpp ExPolygon.cpp ClipperUtils.cpp \
             Circle.cpp ArcFitter.cpp Geometry.cpp Geometry/ConvexHull.cpp \
             Geometry/MedialAxis.cpp Geometry/Voronoi.cpp Geometry/VoronoiUtils.cpp \
             Geometry/VoronoiUtilsCgal.cpp Geometry/VoronoiOffset.cpp ShortestPath.cpp \
             Tesselate.cpp ExtrusionEntity.cpp ExtrusionEntityCollection.cpp Flow.cpp \
             LocalesUtils.cpp TriangleMesh.cpp TriangleMeshSlicer.cpp Format/STL.cpp; do
        case "$f" in
            LocalesUtils.cpp) printf 'cxx\t%s\t-include sstream\n' "$SRC/libslic3r/$f" ;;
            Geometry/VoronoiUtilsCgal.cpp) printf 'cxx\t%s\t-include boost/multiprecision/gmp.hpp\n' "$SRC/libslic3r/$f" ;;
            *) printf 'cxx\t%s\n' "$SRC/libslic3r/$f" ;;
        esac
    done

    # files needing force-includes (transitive-include quirks / CGAL gmp_int)
    printf 'cxx\t%s\t-include thread\n' "$SRC/libslic3r/Feature/FuzzySkin/FuzzySkin.cpp"
    printf 'cxx\t%s\n' "$SRC/libslic3r/MinimumSpanningTree.cpp"
    printf 'cxx\t%s\t-include boost/multiprecision/gmp.hpp\n' "$SRC/libslic3r/Triangulation.cpp"

    # --- full slicing pipeline (census-verified 2026-10-02) ---
    for f in Model.cpp PrintConfig.cpp PrintBase.cpp Print.cpp PrintApply.cpp \
             PrintObject.cpp PrintObjectSlice.cpp PrintRegion.cpp \
             Layer.cpp LayerRegion.cpp PerimeterGenerator.cpp \
             Surface.cpp SurfaceCollection.cpp Slicing.cpp SlicingAdaptive.cpp \
             ElephantFootCompensation.cpp Brim.cpp BridgeDetector.cpp EdgeGrid.cpp \
             MinAreaBoundingBox.cpp MutablePolygon.cpp VariableWidth.cpp \
             PlaceholderParser.cpp GCodeWriter.cpp GCodeReader.cpp Time.cpp Thread.cpp \
             Semver.cpp ObjectID.cpp Config.cpp CustomGCode.cpp GCode.cpp Format/OBJ.cpp Format/objparser.cpp Format/AMF.cpp \
             GCode/WipeTower2.cpp GCode/GCodeProcessor.cpp GCode/ThumbnailData.cpp \
             GCode/AdaptivePAInterpolator.cpp GCode/AdaptivePAProcessor.cpp \
             GCode/PchipInterpolatorHelper.cpp GCode/FanMover.cpp \
             GCode/SmallAreaInfillFlowCompensator.cpp GCode/PrintExtents.cpp \
             GCode/RetractWhenCrossingPerimeters.cpp GCode/AvoidCrossingPerimeters.cpp \
             GCode/ConflictChecker.cpp GCode/SeamPlacer.cpp GCode/TimelapsePosPicker.cpp \
             GCode/CoolingBuffer.cpp GCode/SpiralVase.cpp GCode/PressureEqualizer.cpp \
             GCode/ToolOrdering.cpp GCode/ToolOrderUtils.cpp GCode/WipeTower.cpp \
             Algorithm/LineSplit.cpp Algorithm/RegionExpansion.cpp \
             SLA/IndexedMesh.cpp SVG.cpp \
             FilamentGroupUtils.cpp ParameterUtils.cpp ShortEdgeCollapse.cpp \
             IntersectionPoints.cpp FlushVolPredictor.cpp Geometry/Circle.cpp TriangleSetSampling.cpp FaceDetector.cpp TriangleSelector.cpp BuildVolume.cpp Extruder.cpp PrincipalComponents2D.cpp MultiMaterialSegmentation.cpp FilamentGroup.cpp ContourZ.cpp Feature/Interlocking/InterlockingGenerator.cpp Feature/Interlocking/VoxelUtils.cpp calib.cpp MaterialType.cpp FlushVolCalc.cpp NormalUtils.cpp \
             Preset.cpp PresetBundle.cpp AppConfig.cpp \
             miniz_extension.cpp Format/3mf.cpp Format/bbs_3mf.cpp NSVGUtils.cpp \
             Emboss.cpp ExPolygonsIndex.cpp Orient.cpp CutUtils.cpp \
             Measure.cpp AABBMesh.cpp QuadricEdgeCollapse.cpp TriangleMeshDeal.cpp; do
        case "$f" in
            # host libstdc++ does not leak <memory> transitively into this
            # header (Darwin libc++ does) — same adapter pattern as LocalesUtils
            Format/objparser.cpp) printf 'cxx\t%s\t-include memory\n' "$SRC/libslic3r/$f" ;;
            *) printf 'cxx\t%s\n' "$SRC/libslic3r/$f" ;;
        esac
    done

    # --- added by OrcaSlicer 2.5 (belt printers, IDEX/IMEX, multi-nozzle,
    # exclusion volumes, mixed filaments, precise seam, preset cache) ---
    for f in BeltBrim.cpp BeltGCode.cpp BeltPurge.cpp BeltSliceStrategy.cpp BeltTransform.cpp \
             ClipperZUtils.cpp ConnectedBodies.cpp ExclusionVolumeGeometry.cpp FilamentMixer.cpp \
             IMEXArrange.cpp IMEXHelpers.cpp IMEXZones.cpp InstanceLock.cpp MultiNozzleUtils.cpp \
             PresetCacheFormat.cpp PublishSettings.cpp Zipper.cpp \
             Fill/AdaptiveInfillField.cpp Fill/FillCornerSmoothing.cpp Fill/FillSpiralInset.cpp \
             GCode/BeltBackTransform.cpp GCode/BeltKinematics.cpp \
             GCode/ElegooGCodeProcessorHelper.cpp GCode/ExclusionVolumePathCheck.cpp \
             GCode/ExclusionVolumeTravelAvoidance.cpp GCode/GCodeStatistics.cpp \
             GCode/MachineFrameTransform.cpp GCode/MachineKinematics.cpp \
             GCode/OrderingStrategies.cpp GCode/PreciseSeam.cpp GCode/SeamContour.cpp \
             GCode/WipePathHelpers.cpp GCode/WipeTowerEstimate.cpp \
             Support/BeltFloorContext.cpp; do
        printf 'cxx\t%s\n' "$SRC/libslic3r/$f"
    done

    # 2.5 mesh repair (CGAL) and texture displacement (3MF round-trips its layers)
    for f in ColorDecomposeRecipe.cpp MeshRepair.cpp TextureDisplacement.cpp \
             TextureBake/TextureBakeDebug.cpp TextureBake/TextureBakeDecimate.cpp \
             TextureBake/TextureBakeDisplace.cpp TextureBake/TextureBakeFlip.cpp \
             TextureBake/TextureBakeIndex.cpp TextureBake/TextureBakeMesh.cpp \
             TextureBake/TextureBakePipeline.cpp TextureBake/TextureBakeRegularize.cpp \
             TextureBake/TextureBakeRelocate.cpp TextureBake/TextureBakeRepair.cpp \
             TextureBake/TextureBakeSubdivide.cpp; do
        printf 'cxx\t%s\n' "$SRC/libslic3r/$f"
    done

    # infills
    for f in Fill.cpp FillBase.cpp FillConcentric.cpp FillConcentricInternal.cpp \
             FillCrossHatch.cpp FillGyroid.cpp FillHoneycomb.cpp Fill3DHoneycomb.cpp \
             FillAdaptive.cpp FillLightning.cpp FillLine.cpp FillPlanePath.cpp \
             FillRectilinear.cpp FillTpmsD.cpp FillTpmsFK.cpp \
             Lightning/Generator.cpp Lightning/Layer.cpp Lightning/DistanceField.cpp \
             Lightning/TreeNode.cpp; do
        printf 'cxx\t%s\n' "$SRC/libslic3r/Fill/$f"
    done

    # supports
    for f in SupportCommon.cpp SupportMaterial.cpp SupportSpotsGenerator.cpp \
             TreeSupport.cpp TreeSupport3D.cpp TreeModelVolumes.cpp; do
        printf 'cxx\t%s\n' "$SRC/libslic3r/Support/$f"
    done

    # Arachne wall generator
    for f in WallToolPaths.cpp SkeletalTrapezoidation.cpp SkeletalTrapezoidationGraph.cpp \
             utils/ExtrusionLine.cpp utils/PolylineStitcher.cpp utils/SquareGrid.cpp \
             BeadingStrategy/BeadingStrategy.cpp BeadingStrategy/BeadingStrategyFactory.cpp \
             BeadingStrategy/DistributedBeadingStrategy.cpp BeadingStrategy/LimitedBeadingStrategy.cpp \
             BeadingStrategy/OuterWallInsetBeadingStrategy.cpp BeadingStrategy/RedistributeBeadingStrategy.cpp \
             BeadingStrategy/WideningBeadingStrategy.cpp; do
        printf 'cxx\t%s\n' "$SRC/libslic3r/Arachne/$f"
    done

    # vendored glu-libtess (triangulation backend for Tesselate.cpp)
    # File list mirrors upstream deps_src/glu-libtess/CMakeLists.txt EXACTLY:
    # priorityq-heap.c / priorityq-sort.c are NOT standalone TUs upstream —
    # compiling them duplicates __gl_pqHeap* strong C symbols.
    for f in dict geom memalloc mesh normal priorityq render sweep tess tessmono; do
        printf 'c\t%s\n' "$DEPS/glu-libtess/src/$f.c"
    done

    # vendored semver (version parsing)
    printf 'c\t%s\n' "$DEPS/semver/semver.c"

    # vendored Clipper2 — EXACT list of deps_src/clipper2/CMakeLists.txt
    # (v2.5 dropped Clipper1 entirely; the Z variant is clipper2_z.cpp)
    for f in clipper.engine clipper.offset clipper.rectclip clipper.triangulation clipper2_z; do
        printf 'cxx\t%s\n' "$DEPS/clipper2/Clipper2Lib/src/$f.cpp"
    done

    # expat 2.10.0 (XML for AMF/3mf metadata) — no longer vendored upstream
    # (deps/EXPAT/EXPAT.cmake); fetched into Bridge/cache/, configured by
    # Bridge/shim/expat/expat_config.h
    # (entropy source files follow expat_config.h: arc4random_buf on Apple,
    # getrandom + /dev/urandom elsewhere — expat's own build picks the same way)
    local expat_files="xcs xmlparse xmltok xmlrole"
    if [ "$(uname -s)" = Darwin ]; then
        expat_files="$expat_files random_arc4random_buf"
    else
        expat_files="$expat_files random_getrandom random_dev_urandom"
    fi
    for f in $expat_files; do
        printf 'c\t%s\t%s\n' "$ROOT/Bridge/cache/expat/lib/$f.c" \
            "-DHAVE_EXPAT_CONFIG_H -I$ROOT/Bridge/shim/expat"
    done

    # vendored miniz (zip I/O)
    printf 'c\t%s\n' "$DEPS/miniz/miniz.c"

    # libnoise (fuzzy skin) — full source set
    for f in "$ROOT"/Bridge/cache/Orca-deps-libnoise/src/*.cpp \
             "$ROOT"/Bridge/cache/Orca-deps-libnoise/src/model/*.cpp \
             "$ROOT"/Bridge/cache/Orca-deps-libnoise/src/module/*.cpp; do
        [ -f "$f" ] && printf 'cxx\t%s\n' "$f"
    done

    # boost::filesystem compiled bits — real upstream source (tag matches the
    # installed headers). The preset system (Preset.cpp / PresetBundle.cpp)
    # pulls path iteration + directory ops that headers alone don't provide.
    # windows_file_codecvt is Windows-only.
    for f in path operations directory exception path_traits portability \
             unique_path codecvt_error_category utf8_codecvt_facet; do
        printf 'cxx\t%s\t-std=c++20\n' "$ROOT/Bridge/cache/boost-filesystem-1.90/src/$f.cpp"
    done

    # arrange: libslic3r Arrange/ModelArrange over vendored libnest2d with
    # NLopt 2.5.0 (OrcaSlicer's pin, deps/NLopt/NLopt.cmake). Defines are
    # libnest2d's PUBLIC compile definitions (deps_src/libnest2d/CMakeLists).
    local NEST="-DLIBNEST2D_THREADING_tbb -DLIBNEST2D_STATIC -DLIBNEST2D_OPTIMIZER_nlopt -DLIBNEST2D_GEOMETRIES_libslic3r -I$ROOT/Bridge/cache/nlopt-gen -I$ROOT/Bridge/cache/nlopt/src/api"
    printf 'cxx\t%s\t%s\n' "$SRC/libslic3r/Arrange.cpp" "$NEST"
    printf 'cxx\t%s\t%s\n' "$SRC/libslic3r/ModelArrange.cpp" "$NEST"
    printf 'cxx\t%s\t%s\n' "$DEPS/libnest2d/src/libnest2d.cpp" "$NEST"
    # NLopt C sources — EXACT NLOPT_SOURCES of its CMakeLists.txt (NLOPT_CXX
    # and NLOPT_CXX11 off, as in OrcaSlicer's deps build)
    local NL="$ROOT/Bridge/cache/nlopt/src"
    local NLI="-I$ROOT/Bridge/cache/nlopt-gen -I$NL/api -I$NL/util"
    for d in direct cdirect praxis luksan crs mlsl mma cobyla newuoa neldermead auglag bobyqa isres slsqp esch; do
        NLI="$NLI -I$NL/algs/$d"
    done
    for f in algs/direct/DIRect algs/direct/direct_wrap algs/direct/DIRserial algs/direct/DIRsubrout \
             algs/cdirect/cdirect algs/cdirect/hybrid algs/praxis/praxis \
             algs/luksan/plis algs/luksan/plip algs/luksan/pnet algs/luksan/mssubs algs/luksan/pssubs \
             algs/crs/crs algs/mlsl/mlsl algs/mma/mma algs/mma/ccsa_quadratic algs/cobyla/cobyla \
             algs/newuoa/newuoa algs/neldermead/nldrmd algs/neldermead/sbplx algs/auglag/auglag \
             algs/bobyqa/bobyqa algs/isres/isres algs/slsqp/slsqp algs/esch/esch \
             api/general api/options api/optimize api/deprecated api/f77api \
             util/mt19937ar util/sobolseq util/timer util/stop util/redblack util/qsort_r util/rescale; do
        printf 'c\t%s\t%s\n' "$NL/$f.c" "$NLI"
    done

    # vendored header-only nanosvg: its implementation unit lives in the
    # upstream GUI (BitmapCache.cpp), so the Bridge provides one
    printf 'cxx\t%s\n' "$ROOT/Bridge/engine-cxx/nanosvg_impl.cpp"

    # boost::thread compiled bits (pthread API) — real upstream sources at
    # the installed headers' tag; Format/bbs_3mf.cpp's project auto-backup
    # manager owns a boost::thread. Flags mirror libs/thread/CMakeLists.txt.
    for f in pthread/thread pthread/once future; do
        printf 'cxx\t%s\t-DBOOST_THREAD_SOURCE -DBOOST_THREAD_BUILD_LIB -DBOOST_THREAD_STATIC_LINK -DBOOST_THREAD_NO_LIB\n' \
            "$ROOT/Bridge/cache/boost-thread-1.90/src/$f.cpp"
    done

    # oneTBB — the real scheduler, so the engine slices on every core like
    # the desktop build (the earlier serial stand-in headers are retired).
    # EXACT source list of oneTBB's src/tbb/CMakeLists.txt; defines are its
    # static-library set. ORCAPAD_TBB_ARCH_FLAGS carries the x86-only
    # -mrtm/-mwaitpkg the host test build needs (empty for arm64 targets).
    local TBB="$ROOT/Bridge/cache/oneTBB"
    local TBBF="-D__TBB_BUILD -D__TBB_DYNAMIC_LOAD_ENABLED=0 -D__TBB_SOURCE_DIRECTLY_INCLUDED=1 -D__TBB_SKIP_DEPENDENCY_SIGNATURE_VERIFICATION=1${ORCAPAD_TBB_ARCH_FLAGS:+ $ORCAPAD_TBB_ARCH_FLAGS}"
    for f in address_waiter allocator arena arena_slot concurrent_bounded_queue \
             dynamic_link exception governor global_control itt_notify main market \
             tcm_adaptor misc misc_ex observer_proxy parallel_pipeline private_server \
             profiling rml_tbb rtm_mutex rtm_rw_mutex semaphore small_object_pool task \
             task_dispatcher task_group_context thread_dispatcher \
             thread_request_serializer threading_control version queuing_rw_mutex; do
        printf 'cxx\t%s\t%s\n' "$TBB/src/tbb/$f.cpp" "$TBBF"
    done

    # Draco 1.5.7 (engine_fetch_deps): the codec, without its transcoder,
    # tools and tests. DRC import / export, and the calibration models.
    local DRACO="$ROOT/Bridge/cache/draco"
    while IFS= read -r f; do
        printf 'cxx\t%s\t-I%s/src -I%s/gen -w\n' "$f" "$DRACO" "$DRACO"
    done < <(find "$DRACO/src/draco" -name '*.cc' \
                 ! -name '*_test*' ! -path '*/tools/*' ! -path '*/javascript/*' ! -path '*/maya/*' \
                 ! -path '*/unity/*' ! -path '*/webgpu/*' ! -path '*/animation/*' ! -path '*/scene/*' \
                 ! -path '*/material/*' ! -path '*/texture/*' ! -path '*/io/*' ! -name 'draco_test*' \
                 | LC_ALL=C sort)
    printf 'cxx\t%s\t-I%s/src -I%s/gen\n' "$SRC/libslic3r/Format/DRC.cpp" "$DRACO" "$DRACO"

    # STEP import, over OpenCASCADE (Bridge/tools/fetch-occt.sh; its headers
    # are on both builds' include paths because Model.hpp needs them).
    # It times itself with boost::chrono, taken header-only.
    printf 'cxx\t%s\t-DBOOST_CHRONO_HEADER_ONLY\n' "$SRC/libslic3r/Format/STEP.cpp"

    # boost::iostreams' compiled bit that DRC.cpp maps files with.
    printf 'cxx\t%s\t-DBOOST_IOSTREAMS_SOURCE -DBOOST_IOSTREAMS_NO_LIB\n' \
        "$ROOT/Bridge/cache/boost-iostreams-1.90/src/mapped_file.cpp"

    # Mesh boolean: vendored mcut and the engine's CGAL side.
    for f in bvh frontend hmesh kernel math mcut preproc; do
        printf 'cxx\t%s\t-I%s/include -w\n' "$DEPS/mcut/source/$f.cpp" "$DEPS/mcut"
    done
    printf 'c\t%s\t-I%s/include -w\n' "$DEPS/mcut/source/shewchuk.c" "$DEPS/mcut"
    printf 'cxx\t%s\t-I%s/include -include boost/multiprecision/gmp.hpp\n' "$SRC/libslic3r/MeshBoolean.cpp" "$DEPS/mcut"

    # adapter stubs (loud throws, upstream untouched)
    printf 'cxx\t%s\n' "$ROOT/Bridge/engine-cxx/format_stubs.cpp"
    printf 'cxx\t%s\n' "$ROOT/Bridge/engine-cxx/orca_calibration.cpp"
    # real thumbnail parse/encode (PNG via miniz, QOI vendored; JPEG hits the
    # loud adapter below)
    printf 'cxx\t%s\n' "$SRC/libslic3r/GCode/Thumbnails.cpp"
    printf 'cxx\t%s\n' "$ROOT/Bridge/engine-cxx/jpeg_stubs.cpp"
    printf 'c\t%s\n' "$DEPS/qoi/qoilib.c"

    # our C Bridge boundary
    # (boost_filesystem_shim.cpp is retired: its POSIX implementations were
    # fully superseded by the real boost-filesystem-1.90 sources above, and
    # keeping both defined the same symbols — dead weight on iOS and a
    # multiple-definition hazard whenever both members get linked.)
    # orca_bridge.cpp resolves the full config through vendored nlohmann/json.
    printf 'cxx\t%s\t-I%s\n' "$ROOT/Bridge/engine-cxx/orca_bridge.cpp" \
        "$DEPS/nlohmann"
}

# Fetches ALL build-only third-party sources listed above (idempotent;
# single source of truth — the build scripts and the CI license gate both
# call this, so neither can drift). Pins:
#   cereal v1.3.0, boost.filesystem boost-1.90.0, boost.thread boost-1.90.0,
#   NLopt v2.5.0 (OrcaSlicer's deps/NLopt/NLopt.cmake),
#   libnoise 1.0 (SoftFever/Orca-deps-libnoise)
engine_fetch_deps() {
    local ROOT
    ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    mkdir -p "$ROOT/Bridge/cache"
    if [ ! -f "$ROOT/Bridge/cache/cereal/include/cereal/access.hpp" ]; then
        echo "==> fetching cereal v1.3.0 (OrcaSlicer's pin) into Bridge/cache/" >&2
        git clone -q --depth 1 -b v1.3.0 https://github.com/USCiLab/cereal \
            "$ROOT/Bridge/cache/cereal"
    fi
    [ -f "$ROOT/Bridge/cache/cereal/include/cereal/access.hpp" ] ||
        { echo "FATAL: cereal fetch failed" >&2; return 1; }
    # expat 2.10.0: the release archive and checksum upstream's own
    # deps/EXPAT/EXPAT.cmake pins.
    if [ ! -f "$ROOT/Bridge/cache/expat/lib/xmlparse.c" ]; then
        echo "==> fetching expat 2.10.0 into Bridge/cache/" >&2
        local tmp; tmp="$(mktemp -d)"
        curl -fsSL --retry 3 -o "$tmp/expat.tar.gz" \
            "https://github.com/libexpat/libexpat/releases/download/R_2_10_0/expat-2.10.0.tar.gz"
        local got
        if command -v sha256sum >/dev/null 2>&1; then
            got="$(sha256sum "$tmp/expat.tar.gz" | cut -d' ' -f1)"
        else
            got="$(shasum -a 256 "$tmp/expat.tar.gz" | cut -d' ' -f1)"
        fi
        [ "$got" = "5466a341f9c692ef7a958a6881311be597f8e1ce345984cf78414f54793dea4c" ] ||
            { echo "FATAL: expat archive checksum mismatch ($got)" >&2; rm -rf "$tmp"; return 1; }
        tar -xzf "$tmp/expat.tar.gz" -C "$tmp"
        rm -rf "$ROOT/Bridge/cache/expat"
        mv "$tmp/expat-2.10.0" "$ROOT/Bridge/cache/expat"
        rm -rf "$tmp"
    fi
    [ -f "$ROOT/Bridge/cache/expat/lib/expat.h" ] ||
        { echo "FATAL: expat fetch failed" >&2; return 1; }
    # oneTBB v2022.3.0, pinned by commit. One local change to the fetched
    # copy: __TBB_RESUMABLE_TASKS becomes overridable, and both builds
    # compile with it OFF (the engine never suspends tasks, and the feature
    # needs ucontext, which iOS does not offer to apps).
    local TBB_COMMIT=f1862f38f83568d96e814e469ab61f88336cc595
    if [ ! -f "$ROOT/Bridge/cache/oneTBB/src/tbb/arena.cpp" ]; then
        echo "==> fetching oneTBB v2022.3.0 into Bridge/cache/" >&2
        rm -rf "$ROOT/Bridge/cache/oneTBB"
        git clone -q --depth 1 -b v2022.3.0 https://github.com/uxlfoundation/oneTBB \
            "$ROOT/Bridge/cache/oneTBB"
    fi
    [ "$(git -C "$ROOT/Bridge/cache/oneTBB" rev-parse HEAD)" = "$TBB_COMMIT" ] ||
        { echo "FATAL: Bridge/cache/oneTBB is not oneTBB v2022.3.0 ($TBB_COMMIT)" >&2; return 1; }
    local TBB_CONFIG="$ROOT/Bridge/cache/oneTBB/include/oneapi/tbb/detail/_config.h"
    if ! grep -q '^#ifndef __TBB_RESUMABLE_TASKS$' "$TBB_CONFIG"; then
        perl -0pi -e 's/^(#define __TBB_RESUMABLE_TASKS\s+.*)$/#ifndef __TBB_RESUMABLE_TASKS\n$1\n#endif/m' "$TBB_CONFIG"
    fi
    grep -q '^#ifndef __TBB_RESUMABLE_TASKS$' "$TBB_CONFIG" ||
        { echo "FATAL: could not make __TBB_RESUMABLE_TASKS overridable in oneTBB" >&2; return 1; }
    # Draco 1.5.7 (OrcaSlicer's pin, deps/Draco/Draco.cmake), by commit.
    local DRACO_COMMIT=8786740086a9f4d83f44aa83badfbea4dce7a1b5
    if [ ! -f "$ROOT/Bridge/cache/draco/src/draco/mesh/mesh.h" ]; then
        echo "==> fetching Draco 1.5.7 into Bridge/cache/" >&2
        rm -rf "$ROOT/Bridge/cache/draco"
        git clone -q --depth 1 -b 1.5.7 https://github.com/google/draco "$ROOT/Bridge/cache/draco"
    fi
    [ "$(git -C "$ROOT/Bridge/cache/draco" rev-parse HEAD)" = "$DRACO_COMMIT" ] ||
        { echo "FATAL: Bridge/cache/draco is not Draco 1.5.7 ($DRACO_COMMIT)" >&2; return 1; }
    if [ ! -f "$ROOT/Bridge/cache/draco/gen/draco/draco_features.h" ]; then
        # What its CMake configure step writes for a default build.
        mkdir -p "$ROOT/Bridge/cache/draco/gen/draco"
        printf '#ifndef DRACO_FEATURES_H_\n#define DRACO_FEATURES_H_\n%s\n%s\n%s\n%s\n%s\n%s\n#endif\n' \
            '#define DRACO_POINT_CLOUD_COMPRESSION_SUPPORTED' '#define DRACO_MESH_COMPRESSION_SUPPORTED' \
            '#define DRACO_NORMAL_ENCODING_SUPPORTED' '#define DRACO_STANDARD_EDGEBREAKER_SUPPORTED' \
            '#define DRACO_PREDICTIVE_EDGEBREAKER_SUPPORTED' '#define DRACO_BACKWARDS_COMPATIBILITY_SUPPORTED' \
            > "$ROOT/Bridge/cache/draco/gen/draco/draco_features.h"
    fi
    if [ ! -f "$ROOT/Bridge/cache/boost-filesystem-1.90/src/path.cpp" ]; then
        echo "==> fetching boost.filesystem 1.90 sources into Bridge/cache/" >&2
        git clone -q --depth 1 -b boost-1.90.0 https://github.com/boostorg/filesystem \
            "$ROOT/Bridge/cache/boost-filesystem-1.90"
    fi
    [ -f "$ROOT/Bridge/cache/boost-filesystem-1.90/src/path.cpp" ] ||
        { echo "FATAL: boost.filesystem fetch failed" >&2; return 1; }
    if [ ! -f "$ROOT/Bridge/cache/boost-iostreams-1.90/src/mapped_file.cpp" ]; then
        echo "==> fetching boost.iostreams 1.90 sources into Bridge/cache/" >&2
        git clone -q --depth 1 -b boost-1.90.0 https://github.com/boostorg/iostreams \
            "$ROOT/Bridge/cache/boost-iostreams-1.90"
    fi
    [ -f "$ROOT/Bridge/cache/boost-iostreams-1.90/src/mapped_file.cpp" ] ||
        { echo "FATAL: boost.iostreams fetch failed" >&2; return 1; }
    if [ ! -f "$ROOT/Bridge/cache/boost-thread-1.90/src/pthread/thread.cpp" ]; then
        echo "==> fetching boost.thread 1.90 sources into Bridge/cache/" >&2
        git clone -q --depth 1 -b boost-1.90.0 https://github.com/boostorg/thread \
            "$ROOT/Bridge/cache/boost-thread-1.90"
    fi
    [ -f "$ROOT/Bridge/cache/boost-thread-1.90/src/pthread/thread.cpp" ] ||
        { echo "FATAL: boost.thread fetch failed" >&2; return 1; }
    if [ ! -f "$ROOT/Bridge/cache/Orca-deps-libnoise/src/noisegen.cpp" ]; then
        echo "==> fetching libnoise 1.0 (SoftFever's Orca-deps pin) into Bridge/cache/" >&2
        git clone -q --depth 1 -b 1.0 https://github.com/SoftFever/Orca-deps-libnoise \
            "$ROOT/Bridge/cache/Orca-deps-libnoise"
    fi
    [ -f "$ROOT/Bridge/cache/Orca-deps-libnoise/src/noisegen.cpp" ] ||
        { echo "FATAL: libnoise fetch failed" >&2; return 1; }
    if [ ! -f "$ROOT/Bridge/cache/nlopt/src/api/nlopt-in.hpp" ]; then
        echo "==> fetching NLopt v2.5.0 (OrcaSlicer's pin) into Bridge/cache/" >&2
        git clone -q --depth 1 -b v2.5.0 https://github.com/stevengj/nlopt \
            "$ROOT/Bridge/cache/nlopt"
    fi
    [ -f "$ROOT/Bridge/cache/nlopt/src/api/nlopt-in.hpp" ] ||
        { echo "FATAL: NLopt fetch failed" >&2; return 1; }
    # configure-time headers (NLopt's CMake would generate these)
    mkdir -p "$ROOT/Bridge/cache/nlopt-gen"
    if [ ! -f "$ROOT/Bridge/cache/nlopt-gen/nlopt.hpp" ] ||
       [ "$ROOT/Bridge/tools/gen_nlopt.py" -nt "$ROOT/Bridge/cache/nlopt-gen/nlopt.hpp" ]; then
        python3 "$ROOT/Bridge/tools/gen_nlopt.py" "$ROOT/Bridge/cache/nlopt" \
            "$ROOT/Bridge/cache/nlopt-gen" || { echo "FATAL: NLopt header generation failed" >&2; return 1; }
    fi
}
