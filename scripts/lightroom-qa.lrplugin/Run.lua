-- B091. Load the plugin copy under build/b091 manually from the plug-in manager.
-- No writes to a catalog unless both its path and the input directory match.
local Tasks = import 'LrTasks'
local Application = import 'LrApplication'
local ExportSession = import 'LrExportSession'
local Path = import 'LrPathUtils'
local File = import 'LrFileUtils'
local root = Path.parent(_PLUGIN.path)
if not root or not root:match('/build/b091$') then return end
local function log(message)
    local out = assert(io.open(root .. '/export.log','a'))
    out:write(tostring(message), '\n')
    out:close()
end
Tasks.startAsyncTask(function()
    local ok, cause = Tasks.pcall(function()
        local cat = Application.activeCatalog()
        if not cat or cat:getPath() ~= root .. '/work/QATones/QATones.lrcat' then
            log('Skipped non-test catalog')
            return
        end
        local keys = {'Exposure2012','Contrast2012','Highlights2012','Shadows2012'}
        for i=0,1 do
            for _,key in ipairs(keys) do
                for _,sign in ipairs({-1,1}) do
                    local name = i..'-'..key..'-'..(sign < 0 and 'minus' or 'plus')
                    local path = root..'/inputs/'..name..'.ARW'
                    local values = {ProcessVersion='15.4', WhiteBalance='As Shot', Exposure2012=0.25,
                        Contrast2012=12, Highlights2012=-18, Shadows2012=22, Whites2012=8, Blacks2012=0,
                        Sharpness=0, LuminanceSmoothing=0, ColorNoiseReduction=0, CameraProfile='Adobe Standard',
                        Look={}}
                    values[key] = sign * (key == 'Exposure2012' and 0.75 or 35)
                    assert(not File.exists(root..'/TIFF/'..name..'.tif'), 'reference already exists '..name)
                    assert(File.exists(path), 'missing '..name)
                    local photo
                    cat:withWriteAccessDo('QA import',function()
                        photo = cat:findPhotoByPath(path) or cat:addPhoto(path)
                    end)
                    assert(photo and photo:getRawMetadata('path') == path, 'input mismatch')
                    cat:withWriteAccessDo('QA tone',function() photo:applyDevelopSettings(values) end)
                    Tasks.sleep(0.3)
                    local actual = photo:getDevelopSettings()
                    assert(actual.CameraProfile == values.CameraProfile, name..' camera profile mismatch')
                    assert(not actual.Look or not actual.Look.Name or actual.Look.Name == '',
                        name..' unexpected Look: '..tostring(actual.Look and actual.Look.Name))
                    assert(actual.WhiteBalance == values.WhiteBalance and tostring(actual.ProcessVersion) == values.ProcessVersion,
                        name..' white balance or process version mismatch')
                    for _,field in ipairs({'Sharpness','LuminanceSmoothing','ColorNoiseReduction','Exposure2012','Contrast2012','Highlights2012','Shadows2012','Whites2012','Blacks2012'}) do
                        assert(tonumber(actual[field]) == values[field], name..' mismatch '..field..' '..tostring(actual[field]))
                    end
                    local session = ExportSession{photosToExport={photo},exportSettings={
                        LR_export_destinationType='specificFolder', LR_export_destinationPathPrefix=root..'/TIFF',
                        LR_export_useSubfolder=false, LR_collisionHandling='skip', LR_renamingTokensOn=false,
                        LR_format='TIFF', LR_tiff_bitDepth=16, LR_tiff_compressionMethod='compressionMethod_None',
                        LR_export_colorSpace='sRGB', LR_size_doConstrain=true, LR_size_resizeType='longEdge',
                        LR_size_maxHeight=900, LR_size_maxWidth=900, LR_size_units='pixels',
                        LR_outputSharpeningOn=false, LR_reimportExportedPhoto=false,
                    }}
                    local rendered = false
                    for _,rendition in session:renditions{} do
                        local success, dest = rendition:waitForRender()
                        assert(success, tostring(dest))
                        assert(dest == root..'/TIFF/'..name..'.tif' and File.exists(dest), 'unexpected output')
                        rendered = true
                        log(name..' '..tostring(actual.CameraProfile)..' '..tostring(actual.ProcessVersion)..' '..tostring(actual[key]))
                    end
                    assert(rendered, 'missing rendition '..name)
                end
            end
        end
        log('DONE')
    end)
    if not ok then log('ERROR '..tostring(cause)) end
end)
