#include <spine/spine.h>

#include "dump.h"

#include <locale.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

using namespace spine;

namespace spine {
SpineExtension *getDefaultExtension() {
    return new DefaultSpineExtension();
}
} // namespace spine

class NoTextureLoader : public TextureLoader {
  public:
    void load(AtlasPage &, const String &) override {}
    void unload(void *) override {}
};

static const float sample_rate = 30;

static void printFloat(float value) {
    if (isfinite(value))
        printf("%.9g", value);
    else
        printf("null");
}

static void printString(const String &value) {
    putchar('"');
    for (const char *c = value.buffer(); c && *c; c++) {
        if (*c == '"' || *c == '\\')
            printf("\\%c", *c);
        else if ((unsigned char)*c < 0x20)
            printf("\\u%04x", *c);
        else
            putchar(*c);
    }
    putchar('"');
}

static void printNames(const char *key, Array<Bone *> &bones) {
    printf("\"%s\":[", key);
    for (size_t i = 0; i < bones.size(); i++) {
        if (i) putchar(',');
        printString(bones[i]->getData().getName());
    }
    putchar(']');
}

static void printNames(const char *key, Array<Slot *> &slots) {
    printf("\"%s\":[", key);
    for (size_t i = 0; i < slots.size(); i++) {
        if (i) putchar(',');
        printString(slots[i]->getData().getName());
    }
    putchar(']');
}

static void printNames(const char *key, Array<Skin *> &skins) {
    printf("\"%s\":[", key);
    for (size_t i = 0; i < skins.size(); i++) {
        if (i) putchar(',');
        printString(skins[i]->getName());
    }
    putchar(']');
}

static void putVertices(Skeleton &skeleton, Slot &slot, Array<float> &buffer) {
    // inactive bones keep stale world transforms
    if (!slot.getBone().isActive()) {
        putNull();
        return;
    }
    Attachment *attachment = slot.getAppliedPose().getAttachment();
    size_t count = 0;
    if (attachment && attachment->getRTTI().isExactly(RegionAttachment::rtti)) {
        RegionAttachment *region = static_cast<RegionAttachment *>(attachment);
        count = 8;
        buffer.setSize(count, 0);
        region->computeWorldVertices(slot, region->getOffsets(slot.getAppliedPose()), buffer, 0, 2);
    } else if (attachment && attachment->getRTTI().instanceOf(VertexAttachment::rtti)) {
        VertexAttachment *vertices = static_cast<VertexAttachment *>(attachment);
        count = vertices->getWorldVerticesLength();
        buffer.setSize(count, 0);
        vertices->computeWorldVertices(skeleton, slot, 0, count, buffer, 0, 2);
    }
    putFloats(buffer.buffer(), (int)count);
}

static const int clip_cells = 4;

/** Covered fraction of each cell of a grid over the clipping polygon bounds */
static void putClip(Skeleton &skeleton, Slot &slot) {
    Attachment *attachment = nullptr;
    if (slot.getBone().isActive()) attachment = slot.getAppliedPose().getAttachment();
    if (!attachment || !attachment->getRTTI().isExactly(ClippingAttachment::rtti)) {
        putNull();
        return;
    }
    ClippingAttachment *clip = static_cast<ClippingAttachment *>(attachment);
    size_t n = clip->getWorldVerticesLength();
    Array<float> world;
    world.setSize(n, 0);
    clip->computeWorldVertices(skeleton, slot, 0, n, world, 0, 2);
    float minX = world[0], minY = world[1], maxX = world[0], maxY = world[1];
    for (size_t i = 2; i < n; i += 2) {
        minX = fminf(minX, world[i]);
        maxX = fmaxf(maxX, world[i]);
        minY = fminf(minY, world[i + 1]);
        maxY = fmaxf(maxY, world[i + 1]);
    }
    SkeletonClipping clipper;
    if (clipper.clipStart(skeleton, slot, clip) == 0) {
        putInt(0);
        return;
    }
    float w = (maxX - minX) / clip_cells, h = (maxY - minY) / clip_cells;
    unsigned short triangles[] = {0, 1, 2, 0, 2, 3};
    float covered[clip_cells * clip_cells];
    for (int cell = 0; cell < clip_cells * clip_cells; cell++) {
        float x = minX + w * (cell % clip_cells), y = minY + h * (cell / clip_cells);
        float quad[] = {x, y, x + w, y, x + w, y + h, x, y + h};
        float uvs[8] = {0};
        clipper.clipTriangles(quad, triangles, 6, uvs, 2);
        Array<float> &v = clipper.getClippedVertices();
        Array<unsigned short> &t = clipper.getClippedTriangles();
        float area = 0;
        for (size_t i = 0; i < t.size(); i += 3) {
            float ax = v[t[i] * 2], ay = v[t[i] * 2 + 1];
            float bx = v[t[i + 1] * 2], by = v[t[i + 1] * 2 + 1];
            float cx = v[t[i + 2] * 2], cy = v[t[i + 2] * 2 + 1];
            area += fabsf((bx - ax) * (cy - ay) - (cx - ax) * (by - ay)) / 2;
        }
        covered[cell] = w * h > 0 ? area / (w * h) : 0;
    }
    putFloats(covered, clip_cells * clip_cells);
    clipper.clipEnd();
}

static void putEvents(Array<Event *> &events) {
    putInt((int)events.size());
    for (size_t i = 0; i < events.size(); i++) {
        Event &event = *events[i];
        putText(event.getData().getName().buffer());
        putInt(event.getInt());
        putFloat(event.getFloat());
        putText(event.getString().buffer());
        putFloat(event.getVolume());
        putFloat(event.getBalance());
        putFloat(event.getTime());
        putText(event.getData().getAudioPath().buffer());
    }
}

static void putSample(
    Skeleton &skeleton,
    const String &skin,
    const String &animation,
    float time,
    Array<Event *> *events,
    Array<float> &buffer
) {
    putText(skin.buffer());
    putText(animation.buffer());
    putFloat(time);
    if (events)
        putEvents(*events);
    else
        putNull();

    Array<Bone *> &bones = skeleton.getBones();
    putInt((int)bones.size());
    for (size_t i = 0; i < bones.size(); i++) {
        BonePose &pose = bones[i]->getAppliedPose();
        if (!bones[i]->isActive()) {
            putNull();
            continue;
        }
        float values[] = {
            pose.getA(),
            pose.getB(),
            pose.getC(),
            pose.getD(),
            pose.getWorldX(),
            pose.getWorldY()
        };
        putFloats(values, 6);
    }

    Array<Slot *> &slots = skeleton.getSlots();
    putInt((int)slots.size());
    for (size_t i = 0; i < slots.size(); i++) {
        SlotPose &pose = slots[i]->getAppliedPose();
        if (pose.getAttachment())
            putText(pose.getAttachment()->getName().buffer());
        else
            putNull();
        Color &color = pose.getColor();
        float light[] = {color.r, color.g, color.b, color.a};
        putFloats(light, 4);
        if (pose.hasDarkColor()) {
            Color &dark = pose.getDarkColor();
            float values[] = {dark.r, dark.g, dark.b};
            putFloats(values, 3);
        } else
            putNull();
        Attachment *attachment = pose.getAttachment();
        Sequence *sequence = nullptr;
        if (attachment && attachment->getRTTI().isExactly(RegionAttachment::rtti))
            sequence = &static_cast<RegionAttachment *>(attachment)->getSequence();
        else if (attachment && attachment->getRTTI().instanceOf(MeshAttachment::rtti))
            sequence = &static_cast<MeshAttachment *>(attachment)->getSequence();
        if (sequence && sequence->getRegions().size() > 1)
            putInt(sequence->resolveIndex(pose));
        else
            putNoSequence();
        putVertices(skeleton, *slots[i], buffer);
        putClip(skeleton, *slots[i]);
    }

    Array<Slot *> &order = skeleton.getDrawOrder().getAppliedPose();
    putInt((int)order.size());
    for (size_t i = 0; i < order.size(); i++) putInt(order[i]->getData().getIndex());
    endFrame();
}

static int printAtlas(Atlas &atlas) {
    Array<AtlasPage *> &pages = atlas.getPages();
    if (pages.size() == 0) {
        fprintf(stderr, "atlas has no pages\n");
        return 1;
    }
    for (size_t i = 0; i < pages.size(); i++) {
        AtlasPage &page = *pages[i];
        printf("page\t");
        printString(page.name);
        printf(
            "\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\n",
            page.width,
            page.height,
            (int)page.format,
            (int)page.minFilter,
            (int)page.magFilter,
            (int)page.uWrap,
            (int)page.vWrap,
            (int)page.pma
        );
    }
    Array<AtlasRegion *> &regions = atlas.getRegions();
    for (size_t i = 0; i < regions.size(); i++) {
        AtlasRegion &region = *regions[i];
        // 4.3 swaps the packed size of rotated regions
        bool swapped = region.getDegrees() == 90;
        int width = swapped ? region.getPackedHeight() : region.getPackedWidth();
        int height = swapped ? region.getPackedWidth() : region.getPackedHeight();
        printf("region\t%d\t", region.getPage()->index);
        printString(region.getName());
        printf("\t%d\t%d\t%d\t%d", region.getX(), region.getY(), width, height);
        float floats[] = {
            region.getU(),
            region.getV(),
            region.getU2(),
            region.getV2(),
            region.getOffsetX(),
            region.getOffsetY()
        };
        for (int f = 0; f < 6; f++) {
            putchar('\t');
            printFloat(floats[f]);
        }
        printf(
            "\t%d\t%d\t%d\t%d\t",
            region.getOriginalWidth(),
            region.getOriginalHeight(),
            region.getDegrees(),
            region.getIndex()
        );
        for (size_t n = 0; n < region.getNames().size(); n++) {
            if (n) putchar(',');
            printf("%s", region.getNames()[n].buffer());
        }
        putchar('\t');
        for (size_t v = 0; v < region.getValues().size(); v++) {
            if (v) putchar(',');
            printFloat(region.getValues()[v]);
        }
        putchar('\n');
    }
    return 0;
}

/** Negative delta restarts physics */
static void updateWorldTransform(Skeleton &skeleton, float delta) {
    if (!getenv("ORACLE_PHYSICS")) return skeleton.updateWorldTransform(Physics_None);
    Array<PhysicsConstraint *> &constraints = skeleton.getPhysicsConstraints();
    for (size_t i = 0; delta < 0 && i < constraints.size(); i++) constraints[i]->reset(skeleton);
    skeleton.update(delta < 0 ? 0 : delta);
    skeleton.updateWorldTransform(Physics_Update);
}

int main(int argc, char **argv) {
    setlocale(LC_ALL, "C");
    NoTextureLoader textureLoader;
    if (argc == 2) {
        Atlas atlas(argv[1], &textureLoader, false);
        return printAtlas(atlas);
    }
    if (argc != 3) {
        fprintf(stderr, "usage: %s <skeleton.json|skeleton.skel> <atlas>\n", argv[0]);
        fprintf(stderr, "       %s <atlas>\n", argv[0]);
        return 2;
    }
    Bone::setYDown(false);

    Atlas atlas(argv[2], &textureLoader, false);
    SkeletonData *data;
    String error;
    size_t length = strlen(argv[1]);
    // .json and .spine-json
    if (length >= 4 && strcmp(argv[1] + length - 4, "json") == 0) {
        SkeletonJson json(atlas);
        data = json.readSkeletonDataFile(argv[1]);
        error = json.getError();
    } else {
        SkeletonBinary binary(atlas);
        data = binary.readSkeletonDataFile(argv[1]);
        error = binary.getError();
    }
    if (!data) {
        fprintf(stderr, "%s\n", error.buffer());
        return 1;
    }

    Skeleton skeleton(*data);
    const char *flip = getenv("ORACLE_FLIP");
    if (flip && strchr(flip, 'x')) skeleton.setScaleX(-1);
    if (flip && strchr(flip, 'y')) skeleton.setScaleY(-1);
    printf("{\"version\":");
    printString(data->getVersion());
    putchar(',');
    printNames("bones", skeleton.getBones());
    putchar(',');
    printNames("slots", skeleton.getSlots());
    putchar(',');
    printNames("skins", data->getSkins());
    printf("}\n");

    Array<float> buffer;
    Array<Event *> events;
    Array<Skin *> &skins = data->getSkins();
    Array<Animation *> &animations = data->getAnimations();
    const String none;
    for (size_t s = 0; s == 0 || s < skins.size(); s++) {
        Skin *skin = s < skins.size() ? skins[s] : nullptr;
        const String &skinName = skin ? skin->getName() : none;
        skeleton.setSkin(skin);
        skeleton.setupPose();
        updateWorldTransform(skeleton, -1);
        putSample(skeleton, skinName, none, 0, nullptr, buffer);

        for (size_t a = 0; a < animations.size(); a++) {
            Animation &animation = *animations[a];
            float duration = animation.getDuration();
            // half frames avoid stepped keys on sample times
            for (int frame = -1; frame < 0 || (frame + 0.5f) / sample_rate < duration; frame++) {
                float time = frame < 0 ? 0 : (frame + 0.5f) / sample_rate;
                float delta = frame < 0 ? -1 : frame == 0 ? time : 1 / sample_rate;
                events.clear();
                if (frame < 0) {
                    animation.apply(
                        skeleton,
                        -1,
                        duration,
                        false,
                        &events,
                        1,
                        MixFrom_Setup,
                        false,
                        false,
                        false
                    );
                }
                skeleton.setupPose();
                animation.apply(
                    skeleton,
                    time,
                    time,
                    false,
                    nullptr,
                    1,
                    MixFrom_Setup,
                    false,
                    false,
                    false
                );
                updateWorldTransform(skeleton, delta);
                putSample(
                    skeleton,
                    skinName,
                    animation.getName(),
                    time,
                    frame < 0 ? &events : nullptr,
                    buffer
                );
            }
        }
    }

    delete data;
    return 0;
}
