from fastapi import FastAPI, File, UploadFile, Form, Request, HTTPException, Body
from fastapi.responses import JSONResponse, FileResponse
from fastapi.middleware.cors import CORSMiddleware
from fastapi.staticfiles import StaticFiles
from typing import Optional
import os

from ImageProcessing import FaceProcessing
from MangoDB import dbOperations
from Shinol.QRgenerate import GenerateShinolQRPDF
from FileUploaders.Files import saveUploadedFile, deleteFileByRelativePath

digitsApis = FastAPI(title="Instant Digits API", version="v4.3.1", docs_url=None, redoc_url=None, openapi_url=None)

digitsApis.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

# Set BASE_FOLDER to one directory up from current, named 'PublicFiles'
BASE_FOLDER = os.path.abspath(os.path.join(os.getcwd(), '..', 'PublicFiles'))
os.makedirs(BASE_FOLDER, exist_ok=True)
digitsApis.mount("/public", StaticFiles(directory=BASE_FOLDER), name="public")

mangoIsOn = dbOperations.checkMongoConnection()

@digitsApis.get("/")
async def hello_world():
    return {"status": True, "apis": "v4.3.1", "message": "Instant Digits APIs"}

@digitsApis.post("/FaceCompareBase64")
async def face_compare_base64(request: Request):
    data = await request.json()
    img1 = data['img1']
    img2 = data['img2']
    uid = data['uid']
    result = FaceProcessing.compareFacesBase64(img1, img2, uid, dbOperations=dbOperations if mangoIsOn else False)
    return result

@digitsApis.post("/ShinolQRGenerator")
async def shinol_qr_generator(request: Request):
    data = await request.json()
    enData = data['enData']
    label = data['label']
    address = data['address']
    filename = GenerateShinolQRPDF(enData, label, address)
    return FileResponse(filename)

@digitsApis.post("/files/uploadAFile/")
async def upload_file_local(
    file: UploadFile = File(...),
    folder: Optional[str] = Form("")
):
    return saveUploadedFile(file, folder, BASE_FOLDER)

@digitsApis.post("/files/deleteAFile/")
async def deleteFile(payload: dict = Body(...)):
    relativePath = payload.get("url")
    return deleteFileByRelativePath(relativePath, BASE_FOLDER)


if __name__ == "__main__":
    import uvicorn
    uvicorn.run("App:digitsApis", port=8085)