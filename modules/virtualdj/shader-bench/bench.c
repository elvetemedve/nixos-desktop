/* Renders VirtualDJ's compiled Visuals shaders off screen and times them.
 *
 * It runs under the same Wine as VirtualDJ, so a shader takes the same path to
 * the GPU: D3D11, wined3d, OpenGL. run.py unpacks the shaders and starts it.
 *
 * Each pass is drawn in horizontal strips, waiting for the GPU after each one.
 * The GPU also draws the desktop, and a single 4K draw of a heavy shader could
 * run long enough for the kernel to reset it. Strips keep every submission to
 * a few milliseconds whatever the shader costs.
 *
 *   vdj-shader-bench.exe <job list> <results> <width> <height> <budget ms>
 *                        [image folder]
 */
#define COBJMACROS
#include <windows.h>
#include <d3d11.h>
#include <d3dcompiler.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define PATH_SIZE 1024
#define MAX_PASSES 6
#define MAX_VARS 16
#define MAX_CBS 4
#define MAX_INPUTS 4
#define MAX_CB 256
/* Enough samples to catch a shader whose cost changes as it animates. */
#define MIN_FRAMES 6
#define MAX_FRAMES 30
/* Seconds of animation covered. Not a multiple of a short loop's length, so
 * the samples do not all land on the same point of a repeating animation. */
#define SPAN 14.3
#define STRIP_MS 12.0

enum input_kind { INPUT_NONE, INPUT_BUFFER, INPUT_AUDIO, INPUT_IMAGE, INPUT_NOISE };

struct surface
{
    ID3D11Texture2D *texture;
    ID3D11ShaderResourceView *srv;
    ID3D11RenderTargetView *rtv;
};

struct var
{
    char name[32];
    int offset;
    char type;
};

struct cbuffer
{
    int slot, size;
    struct var vars[MAX_VARS];
    int var_count;
    ID3D11Buffer *buffer;
};

/* Stored by texture slot. Slots count the inputs a pass has, so channel 1 of
 * a pass with no channel 0 is slot 0. */
struct input
{
    enum input_kind kind;
    int channel;
    int buffer;
    int width, height;
    struct surface image;
};

struct pass
{
    int buffer; /* -1 for the image pass */
    char file[PATH_SIZE];
    struct cbuffer cbs[MAX_CBS];
    int cb_count;
    struct input inputs[MAX_INPUTS];
    ID3D11PixelShader *shader;
    struct surface targets[2];
    int current;
    int strip;
};

struct job
{
    char id[64];
    struct pass passes[MAX_PASSES];
    int pass_count;
};

static ID3D11Device *device;
static ID3D11DeviceContext *context;
static ID3D11VertexShader *vertex_shader;
static ID3D11RasterizerState *rasterizer;
static ID3D11SamplerState *sampler;
static ID3D11Query *query;
static struct surface black, noise, audio;
static LARGE_INTEGER frequency;
static int width, height;

static double now_ms(void)
{
    LARGE_INTEGER t;
    QueryPerformanceCounter(&t);
    return t.QuadPart * 1000.0 / frequency.QuadPart;
}

static void wait_gpu(void)
{
    BOOL done = FALSE;

    ID3D11DeviceContext_End(context, (ID3D11Asynchronous *)query);
    ID3D11DeviceContext_Flush(context);
    while (ID3D11DeviceContext_GetData(context, (ID3D11Asynchronous *)query,
            &done, sizeof(done), 0) != S_OK)
        SwitchToThread();
}

static void release_surface(struct surface *s)
{
    if (s->rtv) ID3D11RenderTargetView_Release(s->rtv);
    if (s->srv) ID3D11ShaderResourceView_Release(s->srv);
    if (s->texture) ID3D11Texture2D_Release(s->texture);
    memset(s, 0, sizeof(*s));
}

static HRESULT create_surface(struct surface *s, int w, int h, DXGI_FORMAT format,
        BOOL target, const void *pixels, int pitch)
{
    D3D11_TEXTURE2D_DESC desc = {0};
    D3D11_SUBRESOURCE_DATA data = {pixels, pitch, 0};
    HRESULT hr;

    desc.Width = w;
    desc.Height = h;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = format;
    desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE | (target ? D3D11_BIND_RENDER_TARGET : 0);

    memset(s, 0, sizeof(*s));
    hr = ID3D11Device_CreateTexture2D(device, &desc, pixels ? &data : NULL, &s->texture);
    if (FAILED(hr)) return hr;
    hr = ID3D11Device_CreateShaderResourceView(device, (ID3D11Resource *)s->texture, NULL, &s->srv);
    if (SUCCEEDED(hr) && target)
        hr = ID3D11Device_CreateRenderTargetView(device, (ID3D11Resource *)s->texture, NULL, &s->rtv);
    if (FAILED(hr)) release_surface(s);
    return hr;
}

static void *load_file(const char *path, size_t *size)
{
    FILE *f = fopen(path, "rb");
    void *data = NULL;
    long length;

    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    length = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (length > 0 && (data = malloc(length)))
    {
        if (fread(data, 1, length, f) != (size_t)length)
        {
            free(data);
            data = NULL;
        }
        else *size = length;
    }
    fclose(f);
    return data;
}

static BOOL load_image(struct input *in, const char *path)
{
    size_t size = 0;
    unsigned int *data = load_file(path, &size);
    BOOL ok = FALSE;

    if (data && size >= 8)
    {
        in->width = data[0];
        in->height = data[1];
        if (size == 8 + (size_t)in->width * in->height * 4)
            ok = SUCCEEDED(create_surface(&in->image, in->width, in->height,
                    DXGI_FORMAT_R8G8B8A8_UNORM, FALSE, data + 2, in->width * 4));
    }
    free(data);
    return ok;
}

static void close_job(struct job *job)
{
    ID3D11ShaderResourceView *none[MAX_INPUTS] = {0};
    int i, k;

    ID3D11DeviceContext_PSSetShaderResources(context, 0, MAX_INPUTS, none);
    ID3D11DeviceContext_OMSetRenderTargets(context, 0, NULL, NULL);
    for (i = 0; i < job->pass_count; ++i)
    {
        struct pass *p = &job->passes[i];
        if (p->shader) ID3D11PixelShader_Release(p->shader);
        for (k = 0; k < p->cb_count; ++k)
            if (p->cbs[k].buffer) ID3D11Buffer_Release(p->cbs[k].buffer);
        release_surface(&p->targets[0]);
        release_surface(&p->targets[1]);
        for (k = 0; k < MAX_INPUTS; ++k)
            release_surface(&p->inputs[k].image);
    }
    ID3D11DeviceContext_Flush(context);
    memset(job, 0, sizeof(*job));
}

static const char *read_job(struct job *job, const char *dir)
{
    char path[PATH_SIZE], line[512], word[32], arg[260];
    struct pass *p = NULL;
    struct cbuffer *cb = NULL;
    FILE *f;
    int a, b;

    snprintf(path, sizeof(path), "%s\\job.txt", dir);
    if (!(f = fopen(path, "r"))) return "no job file";
    while (fgets(line, sizeof(line), f))
    {
        if (sscanf(line, "id %63s", job->id) == 1)
            continue;
        if (sscanf(line, "pass %d %259s", &a, arg) == 2)
        {
            if (job->pass_count == MAX_PASSES)
            {
                fclose(f);
                return "too many passes";
            }
            p = &job->passes[job->pass_count++];
            cb = NULL;
            p->buffer = a;
            p->strip = 4;
            snprintf(p->file, sizeof(p->file), "%s\\%s", dir, arg);
        }
        else if (p && p->cb_count < MAX_CBS && sscanf(line, "cb %d %d", &a, &b) == 2)
        {
            cb = &p->cbs[p->cb_count++];
            cb->slot = a;
            cb->size = b;
        }
        else if (cb && cb->var_count < MAX_VARS
                && sscanf(line, "var %31s %d %c", cb->vars[cb->var_count].name,
                    &cb->vars[cb->var_count].offset, &cb->vars[cb->var_count].type) == 3)
            ++cb->var_count;
        else if (p && sscanf(line, "input %d %d %31s %259s", &a, &b, word, arg) >= 3
                && a >= 0 && a < MAX_INPUTS && b >= 0 && b < MAX_INPUTS)
        {
            struct input *in = &p->inputs[a];
            in->channel = b;
            if (!strcmp(word, "audio"))
                in->kind = INPUT_AUDIO;
            else if (!strcmp(word, "noise"))
                in->kind = INPUT_NOISE;
            else if (!strcmp(word, "buffer"))
            {
                in->kind = INPUT_BUFFER;
                in->buffer = atoi(arg);
            }
            else if (!strcmp(word, "image"))
            {
                snprintf(path, sizeof(path), "%s\\%s", dir, arg);
                in->kind = load_image(in, path) ? INPUT_IMAGE : INPUT_NONE;
            }
        }
    }
    fclose(f);
    return job->pass_count ? NULL : "no passes";
}

static const char *open_job(struct job *job)
{
    D3D11_BUFFER_DESC cb = {0};
    FLOAT clear[4] = {0, 0, 0, 0};
    int i;

    for (i = 0; i < job->pass_count; ++i)
    {
        struct pass *p = &job->passes[i];
        size_t size = 0;
        void *code = load_file(p->file, &size);
        HRESULT hr;
        int c;

        if (!code) return "cannot read shader";
        hr = ID3D11Device_CreatePixelShader(device, code, size, NULL, &p->shader);
        free(code);
        if (FAILED(hr)) return "shader rejected";

        for (c = 0; c < p->cb_count; ++c)
        {
            if (p->cbs[c].size <= 0 || p->cbs[c].size > MAX_CB)
                return "bad constant buffer size";
            cb.ByteWidth = p->cbs[c].size;
            cb.Usage = D3D11_USAGE_DEFAULT;
            cb.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
            if (FAILED(ID3D11Device_CreateBuffer(device, &cb, NULL, &p->cbs[c].buffer)))
                return "cannot create constants";
        }
        if (p->buffer < 0)
        {
            if (FAILED(create_surface(&p->targets[0], width, height,
                    DXGI_FORMAT_R8G8B8A8_UNORM, TRUE, NULL, 0)))
                return "cannot create target";
        }
        else
        {
            int k;
            for (k = 0; k < 2; ++k)
            {
                if (FAILED(create_surface(&p->targets[k], width, height,
                        DXGI_FORMAT_R32G32B32A32_FLOAT, TRUE, NULL, 0)))
                    return "cannot create buffer";
                ID3D11DeviceContext_ClearRenderTargetView(context, p->targets[k].rtv, clear);
            }
        }
    }
    return NULL;
}

static struct pass *find_buffer(struct job *job, int id)
{
    int i;
    for (i = 0; i < job->pass_count; ++i)
        if (job->passes[i].buffer == id) return &job->passes[i];
    return NULL;
}

static void input_size(struct job *job, const struct input *in, float *w, float *h)
{
    *w = *h = 1;
    if (in->kind == INPUT_IMAGE)
    {
        *w = in->width;
        *h = in->height;
    }
    else if (in->kind == INPUT_AUDIO)
    {
        *w = 512;
        *h = 2;
    }
    else if (in->kind == INPUT_NOISE)
    {
        *w = 256;
        *h = 256;
    }
    else if (in->kind == INPUT_BUFFER && find_buffer(job, in->buffer))
    {
        *w = width;
        *h = height;
    }
}

static void update_constants(struct job *job, struct pass *p, struct cbuffer *cb,
        double t, double dt, int frame)
{
    unsigned char data[MAX_CB] = {0};
    int i, k;

    for (i = 0; i < cb->var_count; ++i)
    {
        const struct var *v = &cb->vars[i];
        float *f = (float *)(data + v->offset);

        if (v->offset < 0 || v->offset + 16 > MAX_CB) continue;
        if (!strcmp(v->name, "_iResolution"))
        {
            f[0] = width;
            f[1] = height;
            f[2] = 1;
        }
        else if (!strcmp(v->name, "_iTime") || !strcmp(v->name, "_time"))
            f[0] = t;
        else if (!strcmp(v->name, "_iTimeDelta"))
            f[0] = dt;
        else if (!strcmp(v->name, "_iFrame"))
        {
            if (v->type == 'i') *(int *)f = frame;
            else f[0] = frame;
        }
        else if (!strcmp(v->name, "_iDate"))
        {
            f[0] = 2026;
            f[1] = 10;
            f[2] = 23;
            f[3] = 72000 + t;
        }
        else if (!strcmp(v->name, "_iChannelTime") && v->offset + 64 <= MAX_CB)
        {
            for (k = 0; k < MAX_INPUTS; ++k)
                f[k * 4] = t;
        }
        else if (!strcmp(v->name, "_iChannelResolution") && v->offset + 64 <= MAX_CB)
        {
            for (k = 0; k < MAX_INPUTS; ++k)
                f[k * 4] = f[k * 4 + 1] = f[k * 4 + 2] = 1;
            for (k = 0; k < MAX_INPUTS; ++k)
            {
                int channel = p->inputs[k].channel;
                if (p->inputs[k].kind != INPUT_NONE)
                    input_size(job, &p->inputs[k], &f[channel * 4], &f[channel * 4 + 1]);
            }
        }
    }
    ID3D11DeviceContext_UpdateSubresource(context, (ID3D11Resource *)cb->buffer, 0, NULL, data, 0, 0);
}

/* Stands in for the music: a spectrum that falls with frequency and a kick at
 * 125 BPM, since many shaders react to the sound. */
static void update_audio(double t)
{
    static unsigned char pixels[512 * 2 * 4];
    double beat = exp(-fmod(t, 0.48) * 8.0);
    int x;

    for (x = 0; x < 512; ++x)
    {
        double f = x / 511.0;
        double level = (20 + 210 * (1 - f) * (1 - f) * (0.4 + 0.6 * beat));
        double wave = 127 + 90 * (0.3 + 0.7 * beat) * sin(f * 40 + t * 6);
        memset(&pixels[x * 4], (int)level, 4);
        memset(&pixels[(512 + x) * 4], (int)wave, 4);
    }
    ID3D11DeviceContext_UpdateSubresource(context, (ID3D11Resource *)audio.texture,
            0, NULL, pixels, 512 * 4, 0);
}

static void bind_pass(struct job *job, struct pass *p, double t, double dt, int frame)
{
    ID3D11ShaderResourceView *views[MAX_INPUTS] = {0}, *none[MAX_INPUTS] = {0};
    ID3D11SamplerState *samplers[MAX_INPUTS];
    struct surface *target = p->buffer >= 0 ? &p->targets[!p->current] : &p->targets[0];
    D3D11_VIEWPORT viewport = {0, 0, (FLOAT)width, (FLOAT)height, 0, 1};
    int i;

    ID3D11DeviceContext_PSSetShaderResources(context, 0, MAX_INPUTS, none);
    ID3D11DeviceContext_OMSetRenderTargets(context, 1, &target->rtv, NULL);
    ID3D11DeviceContext_RSSetViewports(context, 1, &viewport);
    ID3D11DeviceContext_PSSetShader(context, p->shader, NULL, 0);
    for (i = 0; i < p->cb_count; ++i)
    {
        update_constants(job, p, &p->cbs[i], t, dt, frame);
        ID3D11DeviceContext_PSSetConstantBuffers(context, p->cbs[i].slot, 1, &p->cbs[i].buffer);
    }

    for (i = 0; i < MAX_INPUTS; ++i)
    {
        const struct input *in = &p->inputs[i];
        struct pass *source;

        samplers[i] = sampler;
        views[i] = black.srv;
        if (in->kind == INPUT_AUDIO) views[i] = audio.srv;
        else if (in->kind == INPUT_IMAGE) views[i] = in->image.srv;
        else if (in->kind == INPUT_NOISE) views[i] = noise.srv;
        else if (in->kind == INPUT_BUFFER && (source = find_buffer(job, in->buffer)))
            views[i] = source->targets[source->current].srv;
    }
    ID3D11DeviceContext_PSSetShaderResources(context, 0, MAX_INPUTS, views);
    ID3D11DeviceContext_PSSetSamplers(context, 0, MAX_INPUTS, samplers);
}

static double draw_pass(struct job *job, struct pass *p, double t, double dt, int frame)
{
    double total = 0;
    int y = 0;

    bind_pass(job, p, t, dt, frame);
    while (y < height)
    {
        int h = min(p->strip, height - y);
        D3D11_RECT rect = {0, y, width, y + h};
        double start, ms;

        ID3D11DeviceContext_RSSetScissorRects(context, 1, &rect);
        start = now_ms();
        ID3D11DeviceContext_Draw(context, 3, 0);
        wait_gpu();
        ms = now_ms() - start;
        total += ms;
        y += h;

        if (ms > STRIP_MS * 1.5) p->strip = max(1, p->strip / 2);
        else if (ms < STRIP_MS / 2) p->strip = min(height, p->strip * 2);
    }
    if (p->buffer >= 0) p->current = !p->current;
    return total;
}

static double draw_frame(struct job *job, double t, double dt, int frame)
{
    double total = 0;
    int i;

    update_audio(t);
    for (i = 0; i < job->pass_count; ++i)
        total += draw_pass(job, &job->passes[i], t, dt, frame);
    return total;
}

/* The first draw is when Wine and the driver compile the shader. Timed apart,
 * since it is a one-off stall when VirtualDJ switches shader. */
static double compile_shaders(struct job *job)
{
    D3D11_RECT rect = {0, 0, 1, 1};
    double start = now_ms();
    int i;

    for (i = 0; i < job->pass_count; ++i)
    {
        bind_pass(job, &job->passes[i], 0, 0, 0);
        ID3D11DeviceContext_RSSetScissorRects(context, 1, &rect);
        ID3D11DeviceContext_Draw(context, 3, 0);
        wait_gpu();
    }
    return now_ms() - start;
}

static void write_image(struct job *job, const char *folder)
{
    struct pass *image = &job->passes[job->pass_count - 1];
    D3D11_TEXTURE2D_DESC desc;
    D3D11_MAPPED_SUBRESOURCE map;
    ID3D11Texture2D *copy;
    char path[PATH_SIZE];
    FILE *f;
    int x, y;

    ID3D11Texture2D_GetDesc(image->targets[0].texture, &desc);
    desc.Usage = D3D11_USAGE_STAGING;
    desc.BindFlags = 0;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    if (FAILED(ID3D11Device_CreateTexture2D(device, &desc, NULL, &copy))) return;
    ID3D11DeviceContext_CopyResource(context, (ID3D11Resource *)copy,
            (ID3D11Resource *)image->targets[0].texture);
    if (SUCCEEDED(ID3D11DeviceContext_Map(context, (ID3D11Resource *)copy, 0,
            D3D11_MAP_READ, 0, &map)))
    {
        snprintf(path, sizeof(path), "%s\\%s.ppm", folder, job->id);
        if ((f = fopen(path, "wb")))
        {
            fprintf(f, "P6\n%d %d\n255\n", width, height);
            for (y = 0; y < height; ++y)
            {
                const unsigned char *row = (unsigned char *)map.pData + y * map.RowPitch;
                for (x = 0; x < width; ++x)
                    fwrite(row + x * 4, 1, 3, f);
            }
            fclose(f);
        }
        ID3D11DeviceContext_Unmap(context, (ID3D11Resource *)copy, 0);
    }
    ID3D11Texture2D_Release(copy);
}

static void run_job(const char *dir, FILE *results, double budget, const char *image_folder)
{
    static struct job job;
    double times[MAX_FRAMES], costs[MAX_FRAMES], compile, spent, first, dt;
    const char *error;
    int frames, count = 0, i;

    memset(&job, 0, sizeof(job));
    if ((error = read_job(&job, dir)) || (error = open_job(&job)))
    {
        fprintf(results, "{\"id\":\"%s\",\"error\":\"%s\"}\n", job.id, error);
        fflush(results);
        close_job(&job);
        return;
    }

    compile = compile_shaders(&job);
    first = draw_frame(&job, 0, 1.0 / 30, 0);
    times[count] = 0;
    costs[count++] = first;
    spent = first;

    /* Light shaders get every sample, and the heaviest the fewest that still
     * cover the animation. */
    frames = first > 0 ? (int)(budget / first) : MAX_FRAMES;
    frames = max(MIN_FRAMES, min(MAX_FRAMES, frames));
    dt = SPAN / (frames - 1);
    for (i = 1; i < frames; ++i)
    {
        double t = i * dt;

        if (spent > budget * 4 && count >= 3) break;
        costs[count] = draw_frame(&job, t, dt, i);
        times[count] = t;
        spent += costs[count++];
    }

    if (image_folder) write_image(&job, image_folder);

    fprintf(results, "{\"id\":\"%s\",\"compile_ms\":%.2f,\"width\":%d,\"height\":%d,\"frames\":[",
            job.id, compile, width, height);
    for (i = 0; i < count; ++i)
        fprintf(results, "%s[%.3f,%.3f]", i ? "," : "", times[i], costs[i]);
    fprintf(results, "]}\n");
    fflush(results);
    close_job(&job);
}

static const char vertex_source[] =
    "struct output { float4 position : SV_Position; float4 color : COLOR0;"
    "                float2 uv : TEXCOORD0; };\n"
    "output main(uint id : SV_VertexID)\n"
    "{\n"
    "    output o;\n"
    "    float2 uv = float2((id << 1) & 2, id & 2);\n"
    "    o.position = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1);\n"
    "    o.color = float4(1, 1, 1, 1);\n"
    "    o.uv = uv;\n"
    "    return o;\n"
    "}\n";

static BOOL setup(void)
{
    static const D3D_FEATURE_LEVEL levels[] =
            {D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_10_1, D3D_FEATURE_LEVEL_10_0};
    pD3DCompile compile;
    D3D11_RASTERIZER_DESC raster = {0};
    D3D11_SAMPLER_DESC sample = {0};
    D3D11_QUERY_DESC event = {D3D11_QUERY_EVENT, 0};
    ID3DBlob *code = NULL, *errors = NULL;
    static const unsigned int black_pixel = 0xff000000;
    static unsigned int noise_pixels[256 * 256];
    unsigned int seed = 12345;
    HMODULE compiler;
    HRESULT hr;
    int i;

    hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, levels, ARRAYSIZE(levels),
            D3D11_SDK_VERSION, &device, NULL, &context);
    if (FAILED(hr))
    {
        fprintf(stderr, "no D3D11 device: %#lx\n", hr);
        return FALSE;
    }
    if (!(compiler = LoadLibraryA("d3dcompiler_47.dll"))
            || !(compile = (pD3DCompile)(void *)GetProcAddress(compiler, "D3DCompile")))
    {
        fprintf(stderr, "no shader compiler\n");
        return FALSE;
    }
    hr = compile(vertex_source, sizeof(vertex_source) - 1, "vertex", NULL, NULL, "main", "vs_4_0",
            0, 0, &code, &errors);
    if (FAILED(hr))
    {
        fprintf(stderr, "vertex shader: %s\n",
                errors ? (char *)ID3D10Blob_GetBufferPointer(errors) : "failed");
        return FALSE;
    }
    hr = ID3D11Device_CreateVertexShader(device, ID3D10Blob_GetBufferPointer(code),
            ID3D10Blob_GetBufferSize(code), NULL, &vertex_shader);
    ID3D10Blob_Release(code);
    if (FAILED(hr)) return FALSE;

    raster.FillMode = D3D11_FILL_SOLID;
    raster.CullMode = D3D11_CULL_NONE;
    raster.DepthClipEnable = TRUE;
    raster.ScissorEnable = TRUE;
    if (FAILED(ID3D11Device_CreateRasterizerState(device, &raster, &rasterizer))) return FALSE;

    sample.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
    sample.AddressU = sample.AddressV = sample.AddressW = D3D11_TEXTURE_ADDRESS_WRAP;
    sample.MaxLOD = D3D11_FLOAT32_MAX;
    if (FAILED(ID3D11Device_CreateSamplerState(device, &sample, &sampler))) return FALSE;
    if (FAILED(ID3D11Device_CreateQuery(device, &event, &query))) return FALSE;

    if (FAILED(create_surface(&black, 1, 1, DXGI_FORMAT_R8G8B8A8_UNORM, FALSE, &black_pixel, 4)))
        return FALSE;
    /* For an input whose type is not known, so the shader has something to
     * work on. */
    for (i = 0; i < 256 * 256; ++i)
    {
        seed = seed * 1664525u + 1013904223u;
        noise_pixels[i] = seed | 0xff000000;
    }
    if (FAILED(create_surface(&noise, 256, 256, DXGI_FORMAT_R8G8B8A8_UNORM, FALSE,
            noise_pixels, 256 * 4)))
        return FALSE;
    if (FAILED(create_surface(&audio, 512, 2, DXGI_FORMAT_R8G8B8A8_UNORM, FALSE, NULL, 0)))
        return FALSE;

    ID3D11DeviceContext_IASetPrimitiveTopology(context, D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    ID3D11DeviceContext_VSSetShader(context, vertex_shader, NULL, 0);
    ID3D11DeviceContext_RSSetState(context, rasterizer);
    return TRUE;
}

int main(int argc, char **argv)
{
    char line[MAX_PATH];
    double budget;
    FILE *list, *results;

    if (argc < 6)
    {
        fprintf(stderr, "usage: %s <job list> <results> <width> <height> <budget ms> [image folder]\n",
                argv[0]);
        return 2;
    }
    width = atoi(argv[3]);
    height = atoi(argv[4]);
    budget = atof(argv[5]);
    QueryPerformanceFrequency(&frequency);

    if (width <= 0 || height <= 0 || budget <= 0) return 2;
    if (!(list = fopen(argv[1], "r")) || !(results = fopen(argv[2], "a")))
    {
        fprintf(stderr, "cannot open the job list or results\n");
        return 2;
    }
    if (!setup()) return 3;

    while (fgets(line, sizeof(line), list))
    {
        line[strcspn(line, "\r\n")] = 0;
        if (line[0]) run_job(line, results, budget, argc > 6 ? argv[6] : NULL);
    }
    fclose(results);
    fclose(list);
    return 0;
}
