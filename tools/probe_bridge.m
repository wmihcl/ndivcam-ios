#import <Foundation/Foundation.h>
#import <sys/mman.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>
#import <stdio.h>
#import <errno.h>

typedef struct {
    int32_t magic, version, enabled, mirror, connected, fps, frames, readyIndex, seq, transport;
    int32_t w[3], h[3], s[3];
    char src[192];
    char msg[192];
} Head;

int main(void) {
    int fd = open("/var/tmp/.ndivcam_bridge", O_RDONLY, 0);
    if (fd < 0) {
        printf("open failed errno=%d\n", errno);
        return 1;
    }

    struct stat st;
    fstat(fd, &st);
    printf("fd=%d file size=%lld\n", fd, (long long)st.st_size);

    size_t size = (size_t)st.st_size;
    void *map = mmap(NULL, size, PROT_READ, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        printf("mmap(%zu) failed errno=%d\n", size, errno);
        return 1;
    }

    Head *h = (Head *)map;
    printf("magic=%d enabled=%d connected=%d fps=%d frames=%d ready=%d seq=%d\n",
           h->magic, h->enabled, h->connected, h->fps, h->frames, h->readyIndex, h->seq);
    printf("src=%s\nmsg=%s\n", h->src, h->msg);
    printf("slot0=%dx%d slot1=%dx%d\n", h->w[0], h->h[0], h->w[1], h->h[1]);
    return 0;
}
